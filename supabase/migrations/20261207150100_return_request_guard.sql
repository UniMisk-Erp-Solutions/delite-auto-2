-- Atomic "check remaining quantity, then insert" for return requests. Returns null when the order
-- line has no eligible units left. Called only by the return-request function (service role).
create or replace function public.return_request_create(
  p_user_id uuid,
  p_order_id uuid,
  p_odoo_sale_order_id integer,
  p_odoo_partner_id integer,
  p_odoo_variant_id integer,
  p_odoo_picking_id integer,
  p_quantity integer,
  p_max_quantity integer,
  p_type public.return_request_type,
  p_reason public.return_request_reason,
  p_note text,
  p_replacement_variant_id integer
) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  already integer;
  new_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_order_id::text || ':' || p_odoo_variant_id::text, 0));

  select coalesce(sum(r.quantity), 0) into already
  from public.return_requests r
  where r.order_id = p_order_id and r.odoo_variant_id = p_odoo_variant_id and r.status <> 'rejected';

  if already + p_quantity > p_max_quantity then
    return null;
  end if;

  insert into public.return_requests (user_id, order_id, odoo_sale_order_id, odoo_partner_id, odoo_variant_id,
    odoo_picking_id, quantity, type, reason, note, desired_replacement_variant_id)
  values (p_user_id, p_order_id, p_odoo_sale_order_id, p_odoo_partner_id, p_odoo_variant_id,
    p_odoo_picking_id, p_quantity, p_type, p_reason, p_note, p_replacement_variant_id)
  returning id into new_id;

  return new_id;
end;
$$;

revoke execute on function public.return_request_create(uuid, uuid, integer, integer, integer, integer, integer, integer, public.return_request_type, public.return_request_reason, text, integer) from public, anon, authenticated;
grant execute on function public.return_request_create(uuid, uuid, integer, integer, integer, integer, integer, integer, public.return_request_type, public.return_request_reason, text, integer) to service_role;
