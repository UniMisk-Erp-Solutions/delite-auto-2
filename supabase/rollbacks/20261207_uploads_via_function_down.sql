create policy "marketing_media_insert_admin" on storage.objects for insert to authenticated
  with check (bucket_id = 'marketing-media' and (select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));
create policy "marketing_media_update_admin" on storage.objects for update to authenticated
  using (bucket_id = 'marketing-media' and (select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));
create policy "review_media_insert_own" on storage.objects for insert
  with check (bucket_id = 'review-media' and (select auth.uid())::text = (storage.foldername(name))[1]);
