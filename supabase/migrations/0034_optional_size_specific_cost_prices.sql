-- Optional size-specific cost prices. Missing rows always fall back to products.cost_price.
create table if not exists public.product_variant_costs (
  variant_id uuid primary key references public.product_variants(id) on delete cascade,
  cost_price numeric(12,2) not null check (cost_price >= 0),
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id)
);
alter table public.product_variant_costs enable row level security;
grant select, insert, update, delete on public.product_variant_costs to authenticated;
drop policy if exists "Active employees can read variant costs" on public.product_variant_costs;
create policy "Active employees can read variant costs"
on public.product_variant_costs for select to authenticated
using (public.current_employee_role() in ('Admin','Manager','Cashier','Staff'));
drop policy if exists "Only admins manage variant costs" on public.product_variant_costs;
create policy "Only admins manage variant costs"
on public.product_variant_costs for all to authenticated
using (public.current_employee_role() = 'Admin')
with check (public.current_employee_role() = 'Admin');

-- Preserve the existing checkout flow and snapshot the optional size cost into sale_items.
create or replace function public.complete_sale_unchecked(
  p_items jsonb,
  p_discount numeric default 0,
  p_payment_method text default 'Cash',
  p_amount_received numeric default 0
)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_item jsonb; v_variant record; v_qty integer;
  v_subtotal numeric(12,2) := 0; v_discount numeric(12,2); v_total numeric(12,2);
  v_received numeric(12,2); v_change numeric(12,2); v_sale_id uuid;
  v_invoice_no text; v_created_at timestamptz;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Sale must contain at least one item'; end if;
  if p_payment_method not in ('Cash','Card','Bank Transfer') then raise exception 'Unsupported payment method'; end if;
  v_discount := coalesce(p_discount,0); v_received := coalesce(p_amount_received,0);
  if v_discount < 0 then raise exception 'Discount cannot be negative'; end if;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    if coalesce(v_item->>'variant_id','') = '' then raise exception 'Invalid product variant'; end if;
    if coalesce((v_item->>'quantity')::integer,0) <= 0 then raise exception 'Quantity must be a positive whole number'; end if;
    select pv.id,pv.size,pv.colour,pv.barcode,p.id as product_id,p.product_no,p.name,p.sku,p.selling_price,p.cost_price
      into v_variant from public.product_variants pv join public.products p on p.id=pv.product_id
     where pv.id=(v_item->>'variant_id')::uuid and p.active=true;
    if not found then raise exception 'Product variant not found or inactive'; end if;
    v_qty := (v_item->>'quantity')::integer;
    if not exists(select 1 from public.stock_balances sb where sb.variant_id=v_variant.id and sb.quantity>=v_qty) then
      raise exception 'Insufficient stock for % / % / %',v_variant.name,v_variant.size,v_variant.colour;
    end if;
    v_subtotal := v_subtotal + (v_variant.selling_price*v_qty);
  end loop;

  if v_discount>v_subtotal then raise exception 'Discount cannot exceed subtotal'; end if;
  v_total := v_subtotal-v_discount;
  if v_received<v_total then raise exception 'Amount received is less than sale total'; end if;
  if p_payment_method<>'Cash' and v_received<>v_total then raise exception 'For card or bank transfer, amount received must equal the sale total'; end if;
  v_change := case when p_payment_method='Cash' then v_received-v_total else 0 end;
  v_invoice_no := 'INV-'||to_char(now(),'YYYYMMDD')||'-'||lpad(nextval('public.invoice_no_seq')::text,6,'0');
  insert into public.sales(invoice_no,subtotal,discount,total,payment_method,amount_received,change_amount,cashier_id)
  values(v_invoice_no,v_subtotal,v_discount,v_total,p_payment_method,v_received,v_change,auth.uid())
  returning id,created_at into v_sale_id,v_created_at;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'quantity')::integer;
    select pv.id,pv.size,pv.colour,p.product_no,p.name,p.sku,p.selling_price,
      coalesce((select pvc.cost_price from public.product_variant_costs pvc where pvc.variant_id=pv.id),p.cost_price) as cost_price
      into v_variant from public.product_variants pv join public.products p on p.id=pv.product_id
     where pv.id=(v_item->>'variant_id')::uuid and p.active=true;
    update public.stock_balances set quantity=quantity-v_qty,updated_at=now()
     where variant_id=v_variant.id and quantity>=v_qty;
    if not found then raise exception 'Stock changed during checkout; please retry'; end if;
    insert into public.sale_items(sale_id,variant_id,product_no,product_name,sku,size,colour,quantity,unit_price,unit_cost,line_total)
    values(v_sale_id,v_variant.id,v_variant.product_no,v_variant.name,v_variant.sku,v_variant.size,v_variant.colour,
      v_qty,v_variant.selling_price,v_variant.cost_price,v_variant.selling_price*v_qty);
    insert into public.stock_movements(variant_id,quantity_change,reason,created_by)
    values(v_variant.id,-v_qty,'Sale '||v_invoice_no,auth.uid());
  end loop;
  return jsonb_build_object('id',v_sale_id,'invoice_no',v_invoice_no,'subtotal',v_subtotal,'discount',v_discount,
    'total',v_total,'amount_received',v_received,'change_amount',v_change,'payment_method',p_payment_method,'created_at',v_created_at);
end;
$$;
revoke all on function public.complete_sale_unchecked(jsonb,numeric,text,numeric) from public,anon,authenticated;
