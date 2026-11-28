-- VORTEX PC: product discounts, free shipping and offers
alter table public.products
  add column if not exists discount_percent numeric(5,2) not null default 0,
  add column if not exists free_shipping boolean not null default false,
  add column if not exists is_offer boolean not null default false;

alter table public.products
  drop constraint if exists products_discount_percent_check;
alter table public.products
  add constraint products_discount_percent_check
  check (discount_percent >= 0 and discount_percent <= 100);

create or replace function public.create_order(
  p_customer_name text,
  p_phone text,
  p_governorate text,
  p_address text,
  p_notes text,
  p_email text,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_id uuid;
  v_items_total numeric(12,2) := 0;
  v_shipping_fee numeric(12,2);
  v_item jsonb;
  v_product public.products%rowtype;
  v_quantity integer;
  v_items_count integer := 0;
  v_unit_price numeric(12,2);
  v_has_free_shipping boolean := false;
begin
  if nullif(trim(p_customer_name), '') is null
     or nullif(trim(p_phone), '') is null
     or nullif(trim(p_governorate), '') is null
     or nullif(trim(p_address), '') is null then
    raise exception 'يرجى استكمال بيانات العميل والعنوان';
  end if;

  if nullif(trim(coalesce(p_email, '')), '') is not null
     and trim(p_email) !~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$' then
    raise exception 'البريد الإلكتروني غير صحيح';
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'السلة فارغة';
  end if;

  insert into public.orders(customer_name, phone, governorate, address, notes, email, shipping_fee, total, status)
  values (trim(p_customer_name), trim(p_phone), trim(p_governorate), trim(p_address),
          nullif(trim(coalesce(p_notes, '')), ''), nullif(trim(coalesce(p_email, '')), ''),
          0, 0, 'pending')
  returning id into v_order_id;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_items_count := v_items_count + 1;
    if v_items_count > 50 then
      raise exception 'عدد المنتجات في الطلب أكبر من المسموح';
    end if;

    v_quantity := (v_item->>'quantity')::integer;
    if v_quantity < 1 or v_quantity > 100 then
      raise exception 'كمية المنتج غير صحيحة';
    end if;

    select * into v_product
    from public.products
    where id = (v_item->>'product_id')::uuid
      and is_active = true
    for update;

    if not found then
      raise exception 'أحد المنتجات لم يعد متاحاً';
    end if;
    if v_product.stock < v_quantity then
      raise exception 'الكمية المطلوبة غير متاحة للمنتج: %', v_product.name;
    end if;

    v_unit_price := round(v_product.price * (1 - coalesce(v_product.discount_percent, 0) / 100.0), 2);
    if coalesce(v_product.free_shipping, false) then
      v_has_free_shipping := true;
    end if;

    insert into public.order_items(order_id, product_id, product_name, unit_price, quantity, subtotal)
    values (v_order_id, v_product.id, v_product.name, v_unit_price,
            v_quantity, v_unit_price * v_quantity);

    update public.products
    set stock = stock - v_quantity
    where id = v_product.id;

    v_items_total := v_items_total + (v_unit_price * v_quantity);
  end loop;

  -- A free-shipping product in the cart makes shipping free for the order.
  v_shipping_fee := case
    when v_has_free_shipping then 0
    when trim(p_governorate) in ('القاهرة', 'الجيزة', 'الإسكندرية', 'بني سويف') then 100
    else 150
  end;

  update public.orders
  set shipping_fee = v_shipping_fee,
      total = v_items_total + v_shipping_fee
  where id = v_order_id;

  return jsonb_build_object(
    'order_id', v_order_id,
    'subtotal', v_items_total,
    'shipping_fee', v_shipping_fee,
    'total', v_items_total + v_shipping_fee
  );
end;
$$;

revoke all on function public.create_order(text, text, text, text, text, text, jsonb) from public;
grant execute on function public.create_order(text, text, text, text, text, text, jsonb) to anon, authenticated;
