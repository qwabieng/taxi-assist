-- App download centre storage.
--
-- Layout:  app-downloads/manifest.json
--          app-downloads/{rider|driver}/android/releases/{version}/{file}.apk|.aab|metadata.json
--
-- The bucket is private in every project. Only the service role reads or writes it:
-- scripts/release/publish-android.sh uploads, and the website's /download routes hand out
-- short-lived signed URLs. Production's website is public, so production builds are
-- downloadable by anyone; staging's website sits behind Vercel deployment protection,
-- so staging builds stay restricted. No anon/authenticated policies are created.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'app-downloads',
  'app-downloads',
  false,
  262144000, -- 250 MB
  array[
    'application/vnd.android.package-archive',
    'application/octet-stream',
    'application/json',
    'text/plain'
  ]
)
on conflict (id) do update set
  public = false,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
