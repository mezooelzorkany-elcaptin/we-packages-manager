
-- Additive renewal-center state; existing theme and historical records are untouched.
create table public.cb_renewal_cycles (
 customer_id bigint not null references public.customers(id) on delete cascade,
 cycle_date date not null,
 stage text not null check(stage in ('confirmed','paid','debt','activated')),
 payment_method text,
 amount numeric check(amount >= 0),
 order_number text,
 next_date date,
 primary key(customer_id,cycle_date),
 updated_at timestamptz not null default now()
);
alter table public.cb_renewal_cycles enable row level security;
revoke all on public.cb_renewal_cycles from public,anon,authenticated;
grant select,insert,update on public.cb_renewal_cycles to authenticated;
create policy cb_cycle_select on public.cb_renewal_cycles for select to authenticated using(public.cb_user_has_app_role(array['owner','partner']));
create policy cb_cycle_insert on public.cb_renewal_cycles for insert to authenticated with check(public.cb_user_has_app_role(array['owner','partner']));
create policy cb_cycle_update on public.cb_renewal_cycles for update to authenticated using(public.cb_user_has_app_role(array['owner','partner'])) with check(public.cb_user_has_app_role(array['owner','partner']));
create index cb_cycle_date_idx on public.cb_renewal_cycles(cycle_date);

create table public.cb_line_cycle_costs (
 primary_id bigint not null references public.primary_numbers(id) on delete cascade,
 cycle_month date not null check(extract(day from cycle_month)=1),
 cost numeric not null check(cost >= 0),
 primary key(primary_id,cycle_month),
 updated_at timestamptz not null default now()
);
alter table public.cb_line_cycle_costs enable row level security;
revoke all on public.cb_line_cycle_costs from public,anon,authenticated;
grant select,insert,update on public.cb_line_cycle_costs to authenticated;
create policy cb_cost_owner on public.cb_line_cycle_costs for all to authenticated using(public.cb_user_has_app_role(array['owner'])) with check(public.cb_user_has_app_role(array['owner']));

create function public.cb_package_digits(p_text text) returns text language sql immutable security invoker set search_path='' as $$
 select regexp_replace(translate(coalesce(p_text,''),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789'),'[^0-9]','','g')
$$;
revoke all on function public.cb_package_digits(text) from public,anon;
grant execute on function public.cb_package_digits(text) to authenticated;

create function public.cb_atomic_renewal_v1(
 p_customer_id bigint,p_expected_due date,p_expected_last timestamptz,
 p_cycle date,p_next date,p_type text,p_day integer,p_amount numeric,p_payment text,
 p_unpaid boolean,p_primary text,p_consumed boolean,p_shot text,p_notes text
) returns jsonb language plpgsql security invoker set search_path='' as $$
declare c public.customers%rowtype; saved public.customers%rowtype; oldline public.primary_numbers%rowtype; newline public.primary_numbers%rowtype;
  v_order text; v_stamp timestamptz; v_old text; v_new text; v_used numeric; v_notes text; v_primary text; v_prior public.cb_renewal_cycles%rowtype;
  v_cycle date; v_payment text;
begin
 if not public.cb_user_has_app_role(array['owner','partner']) then raise exception 'غير مصرح'; end if;
 if p_customer_id is null or p_next is null or p_amount is null or p_amount < 0 or p_amount > 1000000 or p_unpaid is null or p_consumed is null then raise exception 'بيانات التجديد غير صحيحة'; end if;
 if p_type not in ('day_1','day_16','custom') or p_type is null or (p_type='day_1' and p_day is distinct from 1) or (p_type='day_16' and p_day is distinct from 16) or (p_type='custom' and (p_day is null or p_day not between 1 and 31)) then raise exception 'نظام التجديد غير صحيح'; end if;
 if not p_unpaid and (p_payment is null or length(trim(p_payment))=0 or p_payment='آجل' or length(p_payment)>100) then raise exception 'حدد طريقة الدفع'; end if;
 if p_shot is not null and length(p_shot)>3000000 then raise exception 'صورة الدفع كبيرة'; end if;
 if p_notes is not null and length(p_notes)>3000 then raise exception 'الملاحظات طويلة'; end if;
 select * into c from public.customers where id=p_customer_id and deleted_at is null for update;
 if not found then raise exception 'العميل غير موجود'; end if;
 v_cycle:=coalesce(p_cycle,p_expected_due,p_next);
 if p_cycle is not null and p_expected_due is not null and p_cycle<>p_expected_due then raise exception 'دورة التجديد لا تطابق موعد العميل'; end if;
 v_order:='REN-CB-'||p_customer_id||'-'||md5(coalesce(p_expected_due::text,'none')||'|'||coalesce(extract(epoch from p_expected_last)::text,'none'));
 select * into v_prior from public.cb_renewal_cycles where customer_id=p_customer_id and cycle_date=v_cycle for update;
 if exists(select 1 from public.orders where order_number=v_order and customer_id=p_customer_id) and exists(select 1 from public.invoices where order_number=v_order and customer_id=p_customer_id) then
   return jsonb_build_object('order_number',v_order,'already_saved',true,'next_renewal_date',c.next_renewal_date);
 end if;
 if v_prior.stage='activated' and v_prior.order_number is not null then raise exception 'الدورة مسجلة بالفعل؛ راجع سجل التجديد قبل تكرارها'; end if;
 if c.next_renewal_date is distinct from p_expected_due or c.last_renewed_at is distinct from p_expected_last then raise exception 'بيانات العميل تغيرت؛ حدّث الصفحة قبل التجديد'; end if;
 if c.status is distinct from 'active' then raise exception 'العميل غير نشط'; end if;
 v_old:=public.cb_package_digits(c.primary_number);
 v_new:=public.cb_package_digits(p_primary);
 v_primary:=c.primary_number;
 if v_new<>'' and v_new<>v_old then
   select * into newline from public.primary_numbers where public.cb_package_digits(phone)=v_new for update;
   if not found then raise exception 'الرقم الأساسي غير موجود'; end if;
   v_primary:=newline.phone;
   if p_consumed and v_old<>'' then
     select * into oldline from public.primary_numbers where public.cb_package_digits(phone)=v_old for update;
     if not found then raise exception 'الرقم الأساسي القديم غير موجود'; end if;
     v_used:=coalesce((regexp_match(coalesce(oldline.notes,''),'\[USED_GB:([0-9]+(?:\.[0-9]+)?)\]'))[1]::numeric,0)+greatest(0,c.allocated_gb);
     v_notes:=trim(regexp_replace(coalesce(oldline.notes,''),'\[USED_GB:[0-9]+(?:\.[0-9]+)?\]\s*','','g'));
     update public.primary_numbers set notes=trim(v_notes||' [USED_GB:'||v_used||']'),updated_at=now() where id=oldline.id;
     if not found then raise exception 'لم يتم تثبيت الاستهلاك'; end if;
   end if;
 end if;
 v_stamp:=clock_timestamp();
 v_payment:=case when p_unpaid then 'آجل' else trim(p_payment) end;
 insert into public.orders(order_number,customer_id,subscriber_name,phone,package_name,package_gb,original_price,final_price,payment_method,payment_screenshot,renewal_type,renewal_day,status,primary_number,created_at)
 values(v_order,c.id,c.subscriber_name,c.phone,c.package_name,c.allocated_gb,p_amount,p_amount,v_payment,p_shot,p_type,p_day,case when p_unpaid then 'payment_due' else 'completed' end,v_primary,v_stamp);
 insert into public.invoices(order_number,customer_id,customer_name,phone,package_name,package_gb,original_price,discount_amount,amount,notes,primary_number)
 values(v_order,c.id,c.subscriber_name,c.phone,c.package_name,c.allocated_gb,p_amount,0,p_amount,case when p_unpaid then 'تجديد آجل' else 'تجديد يدوي — '||v_payment end||case when nullif(trim(coalesce(p_notes,'')),'') is not null then ' — '||trim(p_notes) else '' end,v_primary);
 if p_unpaid then
   insert into public.package_debts(customer_id,customer_name,customer_phone,package_name,order_number,amount,status,notes)
   values(c.id,c.subscriber_name,c.phone,c.package_name,v_order,p_amount,'unpaid',nullif(p_notes,''));
 end if;
 update public.customers set primary_number=v_primary,payment_method=v_payment,next_renewal_date=p_next,renewal_type=p_type,renewal_day=p_day,last_renewed_at=v_stamp,last_order_at=v_stamp,total_orders=coalesce(c.total_orders,0)+1,updated_at=v_stamp,status='active',skip_renewal_month=null
 where id=c.id and deleted_at is null returning * into saved;
 if not found or saved.next_renewal_date is distinct from p_next then raise exception 'لم يتم حفظ تاريخ التجديد المطلوب؛ لم يتم تسجيل أي عملية'; end if;
 insert into public.cb_renewal_cycles(customer_id,cycle_date,stage,payment_method,amount,order_number,next_date,updated_at)
 values(c.id,v_cycle,'activated',v_payment,p_amount,v_order,p_next,v_stamp)
 on conflict(customer_id,cycle_date) do update set stage='activated',payment_method=excluded.payment_method,amount=excluded.amount,order_number=excluded.order_number,next_date=excluded.next_date,updated_at=excluded.updated_at;
 return jsonb_build_object('order_number',v_order,'already_saved',false,'next_renewal_date',saved.next_renewal_date);
end;
$$;
revoke all on function public.cb_atomic_renewal_v1(bigint,date,timestamptz,date,date,text,integer,numeric,text,boolean,text,boolean,text,text) from public,anon;
grant execute on function public.cb_atomic_renewal_v1(bigint,date,timestamptz,date,date,text,integer,numeric,text,boolean,text,boolean,text,text) to authenticated;

-- Batch assignment: revalidate capacity under locks, then commit all assignments or none.
create function public.cb_allocate_packages_v1(p_cycle date,p_assignments jsonb) returns integer language plpgsql security invoker set search_path='' as $$
declare a jsonb; c public.customers%rowtype; n public.primary_numbers%rowtype; count_link integer; gb_link numeric; v_total numeric; v_used numeric; v_group integer;
 v_month date:=date_trunc('month',p_cycle)::date; v_num integer:=0; v_phone text;
begin
 if not public.cb_user_has_app_role(array['owner','partner']) then raise exception 'غير مصرح'; end if;
 if p_cycle is null or extract(day from p_cycle) not in (1,16) or jsonb_typeof(p_assignments) is distinct from 'array' or jsonb_array_length(p_assignments)>250 then raise exception 'توزيعة غير صحيحة'; end if;
 lock table public.customers in share row exclusive mode;
 lock table public.primary_numbers in share row exclusive mode;
 for a in select value from jsonb_array_elements(p_assignments) loop
  select * into c from public.customers where id=(a->>'customer_id')::bigint and deleted_at is null for update;
  if not found or c.status<>'active' or c.next_renewal_date is distinct from p_cycle or c.renewal_day is distinct from extract(day from p_cycle)::int or public.cb_package_digits(c.primary_number)<>'' or c.allocated_gb<=0 or (c.skip_renewal_month>=v_month and c.skip_renewal_month<(v_month+interval '1 month')::date) then raise exception 'تغيرت بيانات عميل؛ أعد معاينة التوزيع'; end if;
  select * into n from public.primary_numbers where id=(a->>'primary_id')::bigint for update;
  if not found or not n.is_active then raise exception 'رقم أساسي غير نشط'; end if;
  v_phone:=public.cb_package_digits(n.phone);
  if v_phone='' then raise exception 'رقم أساسي غير صالح'; end if;
  if (select count(*) from public.primary_numbers pn where public.cb_package_digits(pn.phone)=v_phone)<>1 then raise exception 'رقم أساسي مكرر'; end if;
  v_group:=coalesce((regexp_match(coalesce(n.notes,''),'\[GROUP:(1|16)\]'))[1]::int,1);
  v_total:=coalesce((regexp_match(coalesce(n.notes,''),'\[TOTAL_GB:([0-9]+(?:\.[0-9]+)?)\]'))[1]::numeric,0);
  v_used:=coalesce((regexp_match(coalesce(n.notes,''),'\[USED_GB:([0-9]+(?:\.[0-9]+)?)\]'))[1]::numeric,0);
  select count(*)::int,coalesce(sum(greatest(0,cc.allocated_gb)),0) into count_link,gb_link from public.customers cc
   where cc.deleted_at is null and public.cb_package_digits(cc.primary_number)=v_phone
   and (cc.skip_renewal_month is null or cc.skip_renewal_month<v_month or cc.skip_renewal_month>=(v_month+interval '1 month')::date);
  if v_group<>extract(day from p_cycle)::int or count_link>=6 or v_total-v_used-gb_link<c.allocated_gb then raise exception 'السعة أو عدد العملاء تغير؛ أعد معاينة التوزيع'; end if;
  update public.customers set primary_number=n.phone where id=c.id and deleted_at is null;
  if not found then raise exception 'تعذر ربط العميل'; end if;
  v_num:=v_num+1;
 end loop;
 return v_num;
end;
$$;
revoke all on function public.cb_allocate_packages_v1(date,jsonb) from public,anon;
grant execute on function public.cb_allocate_packages_v1(date,jsonb) to authenticated;

-- New atomic renewals use their actual amount and unique order number in the existing income trigger.
CREATE OR REPLACE FUNCTION public.record_customer_renewal_income()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_order text;
  v_atomic record;
begin
  if new.last_renewed_at is distinct from old.last_renewed_at
     and new.last_renewed_at is not null then
    select o.order_number,o.final_price,o.status into v_atomic
    from public.orders o where o.customer_id=new.id and o.order_number like 'REN-CB-%'
      and o.created_at=new.last_renewed_at limit 1;
    if found then
      if v_atomic.status='completed' and not exists(select 1 from public.package_debts d where d.order_number=v_atomic.order_number and d.status='unpaid') then
        insert into public.financial_transactions(customer_id,customer_name,customer_phone,primary_number,package_name,amount,transaction_type,transaction_date,notes,order_number)
        values(new.id,new.subscriber_name,new.phone,new.primary_number,new.package_name,greatest(0,coalesce(v_atomic.final_price,0)),'income',new.last_renewed_at,'تجديد باقة - تسجيل تلقائي من نظام CASH BACK',v_atomic.order_number)
        on conflict(order_number) where order_number is not null do nothing;
      end if;
      return new;
    end if;
    select o.order_number into v_order
    from public.orders o
    where o.customer_id = new.id
      and o.order_number like 'REN-%'
    order by o.created_at desc nulls last
    limit 1;

    if not exists (
      select 1 from public.package_debts d
      where d.order_number = v_order and d.status = 'unpaid'
    ) then
      insert into public.financial_transactions
        (customer_id, customer_name, customer_phone, primary_number, package_name, amount, transaction_type, transaction_date, notes, order_number)
      select new.id, new.subscriber_name, new.phone, new.primary_number, new.package_name,
        greatest(0, coalesce(new.last_price,0) - coalesce(new.discount_amount,0)),
        'income', new.last_renewed_at, 'تجديد باقة - تسجيل تلقائي من نظام CASH BACK',
        'RENEW-CUSTOMER-' || new.id || '-' || floor(extract(epoch from new.last_renewed_at))::bigint
      where not exists (
        select 1 from public.financial_transactions ft
        where ft.order_number = 'RENEW-CUSTOMER-' || new.id || '-' || floor(extract(epoch from new.last_renewed_at))::bigint
      );
    end if;
  end if;
  return new;
end;
$function$
;

create function public.cb_set_renewal_stage_v1(p_customer_id bigint,p_cycle date,p_stage text,p_payment text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare c public.customers%rowtype; existing public.cb_renewal_cycles%rowtype; m date:=date_trunc('month',p_cycle)::date; saved public.cb_renewal_cycles%rowtype; v_amount numeric;
begin
 if not public.cb_user_has_app_role(array['owner','partner']) then raise exception 'غير مصرح'; end if;
 if p_stage not in ('confirmed','paid','debt') or p_stage is null or p_cycle is null then raise exception 'حالة غير صحيحة'; end if;
 select * into c from public.customers where id=p_customer_id and deleted_at is null for update;
 if not found or c.status<>'active' or c.next_renewal_date is distinct from p_cycle or (c.skip_renewal_month>=m and c.skip_renewal_month<(m+interval '1 month')::date) then raise exception 'موعد العميل تغير أو تم استبعاده؛ حدّث القائمة'; end if;
 select * into existing from public.cb_renewal_cycles where customer_id=p_customer_id and cycle_date=p_cycle for update;
 if existing.stage='activated' then raise exception 'تم التفعيل بالفعل؛ راجع سجل العملية'; end if;
 if p_stage='confirmed' and existing.stage in ('paid','debt') then raise exception 'تم تسجيل طريقة الدفع بالفعل'; end if;
 if p_stage='paid' and (p_payment is null or p_payment not in ('الدفع النقدي','فودافون كاش','InstaPay','تحويل بنكي','محفظة إلكترونية')) then raise exception 'حدد طريقة الدفع'; end if;
 v_amount:=greatest(0,coalesce(c.last_price,0)-coalesce(c.discount_amount,0));
 insert into public.cb_renewal_cycles(customer_id,cycle_date,stage,payment_method,amount,updated_at)
 values(c.id,p_cycle,p_stage,case when p_stage='debt' then 'آجل' when p_stage='paid' then p_payment else null end,v_amount,now())
 on conflict(customer_id,cycle_date) do update set stage=excluded.stage,payment_method=excluded.payment_method,amount=excluded.amount,updated_at=excluded.updated_at
 where public.cb_renewal_cycles.stage<>'activated' returning * into saved;
 if not found then raise exception 'تم التفعيل بالفعل'; end if;
 return to_jsonb(saved);
end
$$;
revoke all on function public.cb_set_renewal_stage_v1(bigint,date,text,text) from public,anon;
grant execute on function public.cb_set_renewal_stage_v1(bigint,date,text,text) to authenticated;
