-- Patch 001: lets the admin page see which music clips are already uploaded.
create policy "admins list clips" on storage.objects for select
  using (bucket_id = 'clips' and public.is_admin());
