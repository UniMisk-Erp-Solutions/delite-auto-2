-- Closes direct browser uploads, so every image goes through the media-upload function's content check.
-- Apply ONLY AFTER media-upload is deployed and the new frontend is live: the old upload screens
-- stop working once these policies are gone.
drop policy if exists "marketing_media_insert_admin" on storage.objects;
drop policy if exists "marketing_media_update_admin" on storage.objects;
drop policy if exists "review_media_insert_own" on storage.objects;
