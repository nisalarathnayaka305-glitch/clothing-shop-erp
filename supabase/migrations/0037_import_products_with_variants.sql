create or replace function public.import_products_with_variants(p_products jsonb)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  product_row jsonb;
  variant_row jsonb;
  new_product_id uuid;
  new_variant_id uuid;
begin
  if coalesce(public.current_employee_role(), '') not in ('Admin', 'Manager') then
    raise exception 'Only Admin and Manager can import products';
  end if;
  if p_products is null or jsonb_typeof(p_products) <> 'array' then
    raise exception 'Expected an array of products';
  end if;
  if jsonb_array_length(p_products) not between 1 and 500 then
    raise exception 'Import between 1 and 500 products';
  end if;

  for product_row in select value from jsonb_array_elements(p_products)
  loop
    insert into public.products (name, product_no, sku, category, selling_price, cost_price)
    values (product_row->>'name', product_row->>'product_no', product_row->>'sku',
      product_row->>'category', (product_row->>'selling_price')::numeric, (product_row->>'cost_price')::numeric)
    returning id into new_product_id;

    for variant_row in select value from jsonb_array_elements(coalesce(product_row->'variants', '[]'::jsonb))
    loop
      insert into public.product_variants (product_id, size, colour)
      values (new_product_id, variant_row->>'size', variant_row->>'colour')
      returning id into new_variant_id;

      insert into public.stock_balances (variant_id) values (new_variant_id);

      if variant_row->>'cost_price' is not null then
        insert into public.product_variant_costs (variant_id, cost_price, updated_by)
        values (new_variant_id, (variant_row->>'cost_price')::numeric, auth.uid());
      end if;
    end loop;
  end loop;
end;
$$;

revoke all on function public.import_products_with_variants(jsonb) from public, anon;
grant execute on function public.import_products_with_variants(jsonb) to authenticated;
