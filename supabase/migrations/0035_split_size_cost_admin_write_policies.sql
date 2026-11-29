-- Keep the read policy separate from write policies so ordinary employees do not match an ALL policy for SELECT.
drop policy if exists "Only admins manage variant costs" on public.product_variant_costs;
create policy "Only admins insert variant costs" on public.product_variant_costs
for insert to authenticated with check (public.current_employee_role() = 'Admin');
create policy "Only admins update variant costs" on public.product_variant_costs
for update to authenticated using (public.current_employee_role() = 'Admin')
with check (public.current_employee_role() = 'Admin');
create policy "Only admins delete variant costs" on public.product_variant_costs
for delete to authenticated using (public.current_employee_role() = 'Admin');
