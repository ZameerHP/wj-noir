-- Migration: Ensure sale schedule does not block campaigns re-saved after an old end_date
-- Migration file: 202611280001_sale_schedule_safety.sql

create or replace function public.create_order(
  p_customer_name text,
  p_email text,
  p_phone text,
  p_address text,
  p_city text,
  p_state text,
  p_postal_code text,
  p_country text,
  p_notes text,
  p_payment_method text,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
  v_sale public.sale_settings;
  v_sale_active boolean := false;
  v_item_count integer;
  v_distinct_count integer;
  v_valid_count integer;
  v_total numeric(10, 2);
begin
  if length(trim(coalesce(p_customer_name, ''))) not between 1 and 120
    or length(trim(coalesce(p_email, ''))) > 254
    or trim(coalesce(p_email, '')) !~* '^[A-Z0-9.!#$%&''*+/=?^_`{|}~-]+@[A-Z0-9.-]+\.[A-Z]{2,}$'
    or length(trim(coalesce(p_phone, ''))) > 30
    or trim(coalesce(p_phone, '')) !~ '^[+0-9 ().-]+$'
    or length(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g')) < 10
    or length(trim(coalesce(p_address, ''))) not between 1 and 300
    or length(trim(coalesce(p_city, ''))) not between 1 and 100
    or length(trim(coalesce(p_state, ''))) not between 1 and 100
    or length(trim(coalesce(p_postal_code, ''))) not between 1 and 20
    or length(trim(coalesce(p_country, ''))) not between 1 and 100
    or length(coalesce(p_notes, '')) > 1000
    or coalesce(p_payment_method, '') <> 'Cash on Delivery' then
    raise exception 'Please provide valid customer and delivery details.';
  end if;

  if jsonb_typeof(p_items) <> 'array'
    or jsonb_array_length(p_items) not between 1 and 10 then
    raise exception 'Please select valid products.';
  end if;

  select count(*), count(distinct requested.product_id)
  into v_item_count, v_distinct_count
  from jsonb_to_recordset(p_items) as requested(product_id text, quantity integer);

  if v_item_count <> v_distinct_count then
    raise exception 'Duplicate products are not allowed.';
  end if;

  select * into v_sale from public.sale_settings where id = 'active' limit 1;
  if found and v_sale.is_active then
    if (
      (v_sale.end_date is not null and v_sale.end_date < now() and v_sale.updated_at > v_sale.end_date)
      or (
        (v_sale.start_date is null or now() >= v_sale.start_date)
        and (v_sale.end_date is null or now() <= v_sale.end_date)
      )
    ) then
      v_sale_active := true;
    end if;
  end if;

  with custom_from_sale as (
    select
      elem->>'id' as product_id,
      coalesce(elem->>'title', upper(elem->>'id')) as product_name,
      coalesce(elem->>'image', 'assets/dark-collection.webp') as product_image,
      coalesce(elem->>'category', 'FOR HIM') as category,
      coalesce((elem->>'price')::numeric, 2499::numeric) as original_price
    from jsonb_array_elements(
      case
        when jsonb_typeof(v_sale.custom_prices->'__custom_products') = 'array'
        then v_sale.custom_prices->'__custom_products'
        else '[]'::jsonb
      end
    ) as elem
    where elem->>'id' is not null and trim(elem->>'id') <> ''
  ),
  catalog(product_id, product_name, product_image, category, original_price) as (
    select id, title, image, category, price
    from public.products
    union all
    select product_id, product_name, product_image, category, original_price
    from custom_from_sale
    union all
    select 'the-office', 'The Office', 'assets/wj-noir-the-office.png', 'FOR HIM', 2999::numeric
    where not exists (select 1 from public.products where id = 'the-office')
      and not exists (select 1 from custom_from_sale where product_id = 'the-office')
    union all
    select 'ice-desire', 'Ice Desire', 'assets/wj-noir-ice-desire.png', 'FOR HIM', 2499::numeric
    where not exists (select 1 from public.products where id = 'ice-desire')
      and not exists (select 1 from custom_from_sale where product_id = 'ice-desire')
    union all
    select 'levoria', 'Lévoria', 'assets/wj-noir-levoria.png', 'FOR HER', 2499::numeric
    where not exists (select 1 from public.products where id = 'levoria')
      and not exists (select 1 from custom_from_sale where product_id = 'levoria')
    union all
    select 'storm', 'STORM', 'assets/dark-collection.webp', 'FOR HIM', 2499::numeric
    where not exists (select 1 from public.products where id = 'storm')
      and not exists (select 1 from custom_from_sale where product_id = 'storm')
  ),
  priced_catalog as (
    select
      cat.product_id,
      cat.product_name,
      cat.product_image,
      case
        when v_sale_active and (
          v_sale.target_type = 'all'
          or (v_sale.target_type = 'category' and cat.category = v_sale.target_category)
          or (v_sale.target_type = 'custom' and v_sale.target_product_ids ? cat.product_id)
        ) then
          case
            when (v_sale.custom_prices ? cat.product_id)
              and (v_sale.custom_prices ->> cat.product_id)::numeric > 0
            then least((v_sale.custom_prices ->> cat.product_id)::numeric, cat.original_price)
            when v_sale.discount_percentage > 0
            then round(cat.original_price * (1.0 - (v_sale.discount_percentage / 100.0)))
            else cat.original_price
          end
        else cat.original_price
      end as unit_price
    from catalog cat
  )
  select count(*), sum(pc.unit_price * requested.quantity)
  into v_valid_count, v_total
  from jsonb_to_recordset(p_items) as requested(product_id text, quantity integer)
  join priced_catalog pc on pc.product_id = requested.product_id
  where requested.quantity between 1 and 99;

  if v_valid_count <> v_item_count then
    raise exception 'One or more products or quantities are invalid.';
  end if;

  insert into public.orders (
    customer_name, email, phone, address, city, state, postal_code, country,
    notes, payment_method, total_amount, status
  ) values (
    trim(p_customer_name), lower(trim(p_email)), trim(p_phone), trim(p_address),
    trim(p_city), trim(p_state), trim(p_postal_code), trim(p_country),
    trim(coalesce(p_notes, '')), 'Cash on Delivery', v_total, 'pending'
  )
  returning * into v_order;

  with custom_from_sale as (
    select
      elem->>'id' as product_id,
      coalesce(elem->>'title', upper(elem->>'id')) as product_name,
      coalesce(elem->>'image', 'assets/dark-collection.webp') as product_image,
      coalesce(elem->>'category', 'FOR HIM') as category,
      coalesce((elem->>'price')::numeric, 2499::numeric) as original_price
    from jsonb_array_elements(
      case
        when jsonb_typeof(v_sale.custom_prices->'__custom_products') = 'array'
        then v_sale.custom_prices->'__custom_products'
        else '[]'::jsonb
      end
    ) as elem
    where elem->>'id' is not null and trim(elem->>'id') <> ''
  ),
  catalog(product_id, product_name, product_image, category, original_price) as (
    select id, title, image, category, price
    from public.products
    union all
    select product_id, product_name, product_image, category, original_price
    from custom_from_sale
    union all
    select 'the-office', 'The Office', 'assets/wj-noir-the-office.png', 'FOR HIM', 2999::numeric
    where not exists (select 1 from public.products where id = 'the-office')
      and not exists (select 1 from custom_from_sale where product_id = 'the-office')
    union all
    select 'ice-desire', 'Ice Desire', 'assets/wj-noir-ice-desire.png', 'FOR HIM', 2499::numeric
    where not exists (select 1 from public.products where id = 'ice-desire')
      and not exists (select 1 from custom_from_sale where product_id = 'ice-desire')
    union all
    select 'levoria', 'Lévoria', 'assets/wj-noir-levoria.png', 'FOR HER', 2499::numeric
    where not exists (select 1 from public.products where id = 'levoria')
      and not exists (select 1 from custom_from_sale where product_id = 'levoria')
    union all
    select 'storm', 'STORM', 'assets/dark-collection.webp', 'FOR HIM', 2499::numeric
    where not exists (select 1 from public.products where id = 'storm')
      and not exists (select 1 from custom_from_sale where product_id = 'storm')
  ),
  priced_catalog as (
    select
      cat.product_id,
      cat.product_name,
      cat.product_image,
      case
        when v_sale_active and (
          v_sale.target_type = 'all'
          or (v_sale.target_type = 'category' and cat.category = v_sale.target_category)
          or (v_sale.target_type = 'custom' and v_sale.target_product_ids ? cat.product_id)
        ) then
          case
            when (v_sale.custom_prices ? cat.product_id)
              and (v_sale.custom_prices ->> cat.product_id)::numeric > 0
            then least((v_sale.custom_prices ->> cat.product_id)::numeric, cat.original_price)
            when v_sale.discount_percentage > 0
            then round(cat.original_price * (1.0 - (v_sale.discount_percentage / 100.0)))
            else cat.original_price
          end
        else cat.original_price
      end as unit_price
    from catalog cat
  )
  insert into public.order_items (order_id, product_name, product_image, size_ml, quantity, unit_price)
  select v_order.id, pc.product_name, pc.product_image, 50, requested.quantity, pc.unit_price
  from jsonb_to_recordset(p_items) as requested(product_id text, quantity integer)
  join priced_catalog pc on pc.product_id = requested.product_id;

  return jsonb_build_object(
    'order_id', v_order.id,
    'order_number', v_order.order_number,
    'total_amount', v_order.total_amount
  );
end;
$$;

revoke all on function public.create_order(text, text, text, text, text, text, text, text, text, text, jsonb) from public;
grant execute on function public.create_order(text, text, text, text, text, text, text, text, text, text, jsonb) to anon, authenticated;
