-- VORTEX PC - Supabase schema
-- Run this file in Supabase SQL Editor for project vortex-pc-store.

create extension if not exists pgcrypto;

-- Profiles: the store uses this table to identify the administrator.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'customer',
  created_at timestamptz not null default now()
);
alter table public.profiles add column if not exists role text not null default 'customer';
alter table public.profiles add column if not exists created_at timestamptz not null default now();

-- Products shown in the public storefront.
create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  description text,
  category text,
  price numeric(12,2) not null default 0 check (price >= 0),
  stock integer not null default 0 check (stock >= 0),
  image_url text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.products add column if not exists name text;
alter table public.products add column if not exists description text;
alter table public.products add column if not exists category text;
alter table public.products add column if not exists price numeric(12,2) not null default 0;
alter table public.products add column if not exists stock integer not null default 0;
alter table public.products add column if not exists image_url text;
alter table public.products add column if not exists is_active boolean not null default true;
alter table public.products add column if not exists created_at timestamptz not null default now();

-- Customer orders and immutable item snapshots.
create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  customer_name text not null,
  phone text not null,
  governorate text not null,
  address text not null,
  notes text,
  total numeric(12,2) not null default 0,
  status text not null default 'pending',
  created_at timestamptz not null default now()
);
alter table public.orders add column if not exists customer_name text;
alter table public.orders add column if not exists phone text;
alter table public.orders add column if not exists governorate text;
alter table public.orders add column if not exists address text;
alter table public.orders add column if not exists notes text;
alter table public.orders add column if not exists total numeric(12,2) not null default 0;
alter table public.orders add column if not exists status text not null default 'pending';
alter table public.orders add column if not exists created_at timestamptz not null default now();

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  product_id uuid references public.products(id) on delete set null,
  product_name text not null,
  unit_price numeric(12,2) not null check (unit_price >= 0),
  quantity integer not null check (quantity > 0),
  subtotal numeric(12,2) not null check (subtotal >= 0),
  created_at timestamptz not null default now()
);
alter table public.order_items add column if not exists product_id uuid references public.products(id) on delete set null;
alter table public.order_items add column if not exists product_name text;
alter table public.order_items add column if not exists unit_price numeric(12,2) not null default 0;
alter table public.order_items add column if not exists quantity integer not null default 1;
alter table public.order_items add column if not exists subtotal numeric(12,2) not null default 0;
alter table public.order_items add column if not exists created_at timestamptz not null default now();

-- Helper avoids recursive RLS checks on profiles.
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

alter table public.profiles enable row level security;
alter table public.products enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;

drop policy if exists "Public can view active products" on public.products;
create policy "Public can view active products"
on public.products for select
to anon, authenticated
using (is_active = true or public.is_admin());

drop policy if exists "Admins manage products" on public.products;
create policy "Admins manage products"
on public.products for all
to authenticated
using (public.is_admin())
with check (public.is_admin());

drop policy if exists "Users view own profile" on public.profiles;
create policy "Users view own profile"
on public.profiles for select
to authenticated
using (id = auth.uid() or public.is_admin());

drop policy if exists "Admins view orders" on public.orders;
create policy "Admins view orders"
on public.orders for select
to authenticated
using (public.is_admin());

drop policy if exists "Admins update orders" on public.orders;
create policy "Admins update orders"
on public.orders for update
to authenticated
using (public.is_admin())
with check (public.is_admin());

drop policy if exists "Admins view order items" on public.order_items;
create policy "Admins view order items"
on public.order_items for select
to authenticated
using (public.is_admin());

-- Customers call this RPC; prices and stock are read and checked on the server.
create or replace function public.create_order(
  p_customer_name text,
  p_phone text,
  p_governorate text,
  p_address text,
  p_notes text,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_id uuid;
  v_total numeric(12,2) := 0;
  v_item jsonb;
  v_product public.products%rowtype;
  v_quantity integer;
  v_items_count integer := 0;
begin
  if nullif(trim(p_customer_name), '') is null
     or nullif(trim(p_phone), '') is null
     or nullif(trim(p_governorate), '') is null
     or nullif(trim(p_address), '') is null then
    raise exception 'يرجى استكمال بيانات العميل والعنوان';
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'السلة فارغة';
  end if;

  insert into public.orders(customer_name, phone, governorate, address, notes, total, status)
  values (trim(p_customer_name), trim(p_phone), trim(p_governorate), trim(p_address),
          nullif(trim(coalesce(p_notes, '')), ''), 0, 'pending')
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

    insert into public.order_items(order_id, product_id, product_name, unit_price, quantity, subtotal)
    values (v_order_id, v_product.id, v_product.name, v_product.price,
            v_quantity, v_product.price * v_quantity);

    update public.products
    set stock = stock - v_quantity
    where id = v_product.id;

    v_total := v_total + (v_product.price * v_quantity);
  end loop;

  update public.orders set total = v_total where id = v_order_id;

  return jsonb_build_object('order_id', v_order_id, 'total', v_total);
end;
$$;

revoke all on function public.create_order(text, text, text, text, text, jsonb) from public;
grant execute on function public.create_order(text, text, text, text, text, jsonb) to anon, authenticated;


-- Latest migration: optional email and automatic shipping fees.
-- VORTEX PC: optional customer email + automatic shipping fees
alter table public.orders add column if not exists email text;
alter table public.orders add column if not exists shipping_fee numeric(12,2) not null default 0;

-- Remove the previous 6-argument version so the RPC call is unambiguous.
drop function if exists public.create_order(text, text, text, text, text, jsonb);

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
begin
  if nullif(trim(p_customer_name), '') is null
     or nullif(trim(p_phone), '') is null
     or nullif(trim(p_governorate), '') is null
     or nullif(trim(p_address), '') is null then
    raise exception 'يرجى استكمال بيانات العميل والعنوان';
  end if;

  if nullif(trim(coalesce(p_email, '')), '') is not null
     and trim(p_email) !~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}$' then
    raise exception 'البريد الإلكتروني غير صحيح';
  end if;

  -- 100 EGP for Cairo, Giza, Alexandria and Beni Suef; 150 EGP elsewhere.
  v_shipping_fee := case
    when trim(p_governorate) in ('القاهرة', 'الجيزة', 'الإسكندرية', 'بني سويف') then 100
    else 150
  end;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'السلة فارغة';
  end if;

  insert into public.orders(customer_name, phone, governorate, address, notes, email, shipping_fee, total, status)
  values (trim(p_customer_name), trim(p_phone), trim(p_governorate), trim(p_address),
          nullif(trim(coalesce(p_notes, '')), ''), nullif(trim(coalesce(p_email, '')), ''),
          v_shipping_fee, 0, 'pending')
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

    insert into public.order_items(order_id, product_id, product_name, unit_price, quantity, subtotal)
    values (v_order_id, v_product.id, v_product.name, v_product.price,
            v_quantity, v_product.price * v_quantity);

    update public.products
    set stock = stock - v_quantity
    where id = v_product.id;

    v_items_total := v_items_total + (v_product.price * v_quantity);
  end loop;

  update public.orders
  set total = v_items_total + v_shipping_fee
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
