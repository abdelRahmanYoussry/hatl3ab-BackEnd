-- =============================================================================
-- 0012 Media size limits (decided 2026-12-01).
--
--   category image 500 KB | question/answer image 2 MB | audio 5 MB | video 15 MB
--
-- Enforced in three places:
--   1. app_settings.media_max_bytes: the numbers (editable without code).
--   2. content_media_plan: rejects a file whose size the sheet sends, and
--      returns max_bytes so the sheet checks files with an unknown size.
--   3. resolve_media (content_publish): rejects an uploaded object that is
--      too big, even if it reached Storage some other way.
-- Plus a hard cap on the buckets themselves (the largest allowed per bucket).
-- If the video limit is ever raised above 15 MB, raise the question-media
-- bucket file_size_limit too.
-- =============================================================================

insert into public.app_settings (key, value, description) values
  ('media_max_bytes',
   '{"category_image": 512000, "image": 2097152, "audio": 5242880, "video": 15728640}',
   'Max media file size in bytes: category image 500 KB, question/answer image 2 MB, audio 5 MB, video 15 MB.')
on conflict (key) do update set value = excluded.value, description = excluded.description;

update storage.buckets set file_size_limit = 512000   where id = 'category-images';
update storage.buckets set file_size_limit = 15728640 where id = 'question-media';

-- Limit for a media type in a bucket.
create or replace function private.media_max_bytes(p_bucket text, p_type public.media_type)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select (private.setting('media_max_bytes') ->>
          case when p_bucket = 'category-images' then 'category_image' else p_type::text end)::bigint;
$$;

-- 1536000 -> '1.5 ميجا', 800000 -> '781 كيلو'.
create or replace function private.format_size(p_bytes bigint)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_bytes >= 1048576 then trim(trailing '.' from trim(trailing '0' from
                                   to_char(round(p_bytes / 1048576.0, 1), 'FM999990.0'))) || ' ميجا'
    else ceil(p_bytes / 1024.0)::bigint || ' كيلو'
  end;
$$;

-- Arabic "too big" message, or null when the size is fine or unknown.
create or replace function private.media_size_error(p_bucket text, p_type public.media_type, p_size bigint)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when p_size is null or p_size <= private.media_max_bytes(p_bucket, p_type) then null
    else 'حجم ' || case
                    when p_bucket = 'category-images' then 'صورة الفئة'
                    when p_type = 'image' then 'الصورة'
                    when p_type = 'audio' then 'الصوت'
                    else 'الفيديو'
                  end
         || ' ' || private.format_size(p_size)
         || '، والحد الأقصى ' || private.format_size(private.media_max_bytes(p_bucket, p_type))
         || '. صغّره وانشر تاني (الطريقة في دليل الشيت)'
  end;
$$;

-- -----------------------------------------------------------------------------
-- content_media_plan: same as 0011, plus
--   in : optional "size" (bytes) per item
--   out: "max_bytes" per item, and an Arabic error when size > max_bytes
-- -----------------------------------------------------------------------------
create or replace function public.content_media_plan(p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_item   jsonb;
  v_out    jsonb := '[]'::jsonb;
  v_bucket text;
  v_ext    text;
  v_type   public.media_type;
  v_path   text;
  v_size   bigint;
  v_error  text;
begin
  for v_item in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    v_bucket := v_item ->> 'bucket';
    v_ext    := lower(coalesce(v_item ->> 'ext', ''));
    v_type   := private.media_type_for(v_bucket, v_ext);

    if v_bucket not in ('category-images', 'question-media') or v_type is null
       or coalesce(v_item ->> 'source', '') = '' then
      v_out := v_out || jsonb_build_object(
        'source', v_item ->> 'source', 'version', v_item ->> 'version', 'bucket', v_bucket,
        'error', case when v_bucket = 'category-images'
                      then 'صورة الفئة لازم تبقى jpg أو png أو webp'
                      else 'نوع الملف مش مدعوم (الصور jpg/png/webp، والفيديو mp4، والصوت mp3/m4a/aac)' end);
      continue;
    end if;

    v_size := case when jsonb_typeof(v_item -> 'size') = 'number' then (v_item ->> 'size')::numeric::bigint end;
    v_error := private.media_size_error(v_bucket, v_type, v_size);
    if v_error is not null then
      v_out := v_out || jsonb_build_object(
        'source', v_item ->> 'source', 'version', v_item ->> 'version', 'bucket', v_bucket,
        'max_bytes', private.media_max_bytes(v_bucket, v_type), 'error', v_error);
      continue;
    end if;

    insert into private.media_files (source, version, bucket_id, path, media_type)
    values (
      v_item ->> 'source',
      coalesce(v_item ->> 'version', ''),
      v_bucket,
      'sheet/' || encode(extensions.digest(
        (v_item ->> 'source') || '|' || coalesce(v_item ->> 'version', ''), 'sha256'), 'hex') || '.' || v_ext,
      v_type
    )
    on conflict (source, version, bucket_id) do nothing;

    select m.path into v_path
    from private.media_files m
    where m.source = v_item ->> 'source'
      and m.version = coalesce(v_item ->> 'version', '')
      and m.bucket_id = v_bucket;

    v_out := v_out || jsonb_build_object(
      'source',       v_item ->> 'source',
      'version',      coalesce(v_item ->> 'version', ''),
      'bucket',       v_bucket,
      'path',         v_path,
      'media_type',   v_type,
      'max_bytes',    private.media_max_bytes(v_bucket, v_type),
      'needs_upload', not exists (
                        select 1 from storage.objects o
                        where o.bucket_id = v_bucket and o.name = v_path));
  end loop;

  return v_out;
end;
$$;

-- -----------------------------------------------------------------------------
-- resolve_media: same as 0011, plus the uploaded object's size must be within
-- the limit (an object with no recorded size is accepted).
-- -----------------------------------------------------------------------------
create or replace function private.resolve_media(p_ref jsonb, p_bucket text, out o_path text, out o_type public.media_type)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_size  bigint;
  v_error text;
begin
  if p_ref is null or jsonb_typeof(p_ref) = 'null' then
    o_path := null;
    o_type := 'none';
    return;
  end if;

  select m.path, m.media_type, (o.metadata ->> 'size')::bigint
  into o_path, o_type, v_size
  from private.media_files m
  join storage.objects o on o.bucket_id = m.bucket_id and o.name = m.path
  where m.source = p_ref ->> 'source'
    and m.version = coalesce(p_ref ->> 'version', '')
    and m.bucket_id = p_bucket;

  if o_path is null then
    raise exception using errcode = 'P0001', message = 'الميديا مترفعتش، جرّب تنشر تاني';
  end if;

  v_error := private.media_size_error(p_bucket, o_type, v_size);
  if v_error is not null then
    raise exception using errcode = 'P0001', message = v_error;
  end if;
end;
$$;
