-- Credit sales must snapshot the same optional size-specific cost as ordinary POS sales.
CREATE OR REPLACE FUNCTION public.complete_credit_sale(p_items jsonb, p_discount numeric DEFAULT 0, p_customer_id uuid DEFAULT NULL::uuid, p_amount_received numeric DEFAULT 0, p_initial_payment_method text DEFAULT 'Cash'::text, p_payment_date date DEFAULT CURRENT_DATE, p_reference_no text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_item jsonb;
  v_variant record;
  v_qty integer;
  v_subtotal numeric(12,2):=0;
  v_discount numeric(12,2);
  v_total numeric(12,2);
  v_received numeric(12,2);
  v_sale_id uuid;
  v_invoice_no text;
  v_created_at timestamptz;
  v_payment_no text;
  v_payment_id uuid;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if coalesce(public.current_employee_role() not in ('Admin','Manager','Cashier'), true) then
    raise exception 'Your role cannot process credit sales';
  end if;
  if p_customer_id is null or not exists(select 1 from public.customers where id=p_customer_id) then
    raise exception 'Select a valid customer for a credit sale';
  end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then
    raise exception 'Sale must contain at least one item';
  end if;
  v_discount:=coalesce(p_discount,0);
  v_received:=coalesce(p_amount_received,0);
  if v_discount<0 then raise exception 'Discount cannot be negative'; end if;
  if v_received<0 or v_received<>round(v_received,2) then raise exception 'Initial payment must be a valid non-negative amount'; end if;
  if p_payment_date is null then raise exception 'Payment date is required'; end if;
  if v_received>0 and (p_initial_payment_method is null or p_initial_payment_method not in ('Cash','Card','Bank Transfer','Cheque')) then
    raise exception 'Select a valid initial payment method';
  end if;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    if coalesce(v_item->>'variant_id','')='' then raise exception 'Invalid product variant'; end if;
    v_qty:=coalesce((v_item->>'quantity')::integer,0);
    if v_qty<=0 then raise exception 'Quantity must be a positive whole number'; end if;
    select pv.id,pv.size,pv.colour,p.product_no,p.name,p.sku,p.selling_price,p.cost_price,sb.quantity
      into v_variant
      from public.product_variants pv
      join public.products p on p.id=pv.product_id
      join public.stock_balances sb on sb.variant_id=pv.id
      where pv.id=(v_item->>'variant_id')::uuid and p.active=true
      for update of sb;
    if not found then raise exception 'Product variant or stock balance not found'; end if;
    if v_variant.quantity<v_qty then raise exception 'Insufficient stock for % / % / %',v_variant.name,v_variant.size,v_variant.colour; end if;
    v_subtotal:=v_subtotal+(v_variant.selling_price*v_qty);
  end loop;

  if v_discount>v_subtotal then raise exception 'Discount cannot exceed subtotal'; end if;
  v_total:=round(v_subtotal-v_discount,2);
  if v_total<=0 then raise exception 'A credit sale must have a positive total'; end if;
  if v_received>=v_total then raise exception 'Initial payment must be less than the total. Use a normal sale for fully paid invoices'; end if;

  v_invoice_no:='INV-'||to_char(now(),'YYYYMMDD')||'-'||lpad(nextval('public.invoice_no_seq')::text,6,'0');
  insert into public.sales(invoice_no,subtotal,discount,total,payment_method,amount_received,change_amount,cashier_id,customer_id)
  values(v_invoice_no,v_subtotal,v_discount,v_total,'Credit',v_received,0,auth.uid(),p_customer_id)
  returning id,created_at into v_sale_id,v_created_at;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_qty:=(v_item->>'quantity')::integer;
    select pv.id,pv.size,pv.colour,p.product_no,p.name,p.sku,p.selling_price,
      coalesce((select pvc.cost_price from public.product_variant_costs pvc where pvc.variant_id=pv.id),p.cost_price) as cost_price
      into v_variant
      from public.product_variants pv join public.products p on p.id=pv.product_id
      where pv.id=(v_item->>'variant_id')::uuid and p.active=true;
    update public.stock_balances set quantity=quantity-v_qty,updated_at=now()
      where variant_id=v_variant.id and quantity>=v_qty;
    if not found then raise exception 'Stock changed during checkout; please retry'; end if;
    insert into public.sale_items(sale_id,variant_id,product_no,product_name,sku,size,colour,quantity,unit_price,unit_cost,line_total)
    values(v_sale_id,v_variant.id,v_variant.product_no,v_variant.name,v_variant.sku,v_variant.size,v_variant.colour,
      v_qty,v_variant.selling_price,v_variant.cost_price,v_variant.selling_price*v_qty);
    insert into public.stock_movements(variant_id,quantity_change,reason,created_by)
    values(v_variant.id,-v_qty,'Credit sale '||v_invoice_no,auth.uid());
  end loop;

  if v_received>0 then
    v_payment_no:='CP-'||to_char(p_payment_date,'YYYYMMDD')||'-'||lpad(nextval('public.customer_payment_no_seq')::text,6,'0');
    insert into public.customer_payments(payment_no,customer_id,sale_id,amount,payment_method,payment_date,reference_no,created_by)
    values(v_payment_no,p_customer_id,v_sale_id,v_received,p_initial_payment_method,p_payment_date,
      nullif(trim(p_reference_no),''),auth.uid()) returning id into v_payment_id;
  end if;

  return jsonb_build_object('id',v_sale_id,'invoice_no',v_invoice_no,'subtotal',v_subtotal,
    'discount',v_discount,'total',v_total,'amount_received',v_received,'change_amount',0,
    'payment_method','Credit','created_at',v_created_at,'outstanding',round(v_total-v_received,2),
    'initial_payment_no',v_payment_no);
end;
$function$

