-- WARNING: reverting this re-opens a self-promotion-to-owner vulnerability. Only for emergency use.
grant update on public.profiles to authenticated;
create policy "reviews_insert_own" on public.product_reviews for insert to authenticated
  with check ((select auth.uid()) = user_id);
