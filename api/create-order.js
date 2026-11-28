const json = (response, status, body) => {
  response.status(status).setHeader('Cache-Control', 'no-store').json(body);
};

const DEFAULT_PRODUCTS = [
  { id: 'the-office', title: 'The Office', price: 2999, category: 'FOR HIM', image: '/assets/wj-noir-the-office.jpg' },
  { id: 'ice-desire', title: 'Ice Desire', price: 2499, category: 'FOR HIM', image: '/assets/wj-noir-ice-desire.jpg' },
  { id: 'levoria', title: 'Lévoria', price: 2499, category: 'FOR HER', image: '/assets/wj-noir-levoria.jpg' }
];

module.exports = async (request, response) => {
  if (request.method !== 'POST') {
    response.setHeader('Allow', 'POST');
    return json(response, 405, { error: 'Method not allowed.' });
  }

  const supabaseUrl = process.env.SUPABASE_URL;
  const supabaseAnonKey = process.env.SUPABASE_ANON_KEY;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY || supabaseAnonKey;

  if (!supabaseUrl || !serviceRoleKey) {
    console.error('Supabase configuration missing in environment.');
    return json(response, 500, { error: 'Ordering backend is not configured.' });
  }

  try {
    const body = request.body || {};
    const customer_name = String(body.customer_name || '').trim();
    const email = String(body.email || '').trim().toLowerCase();
    const phone = String(body.phone || '').trim();
    const address = String(body.address || '').trim();
    const city = String(body.city || '').trim();
    const state = String(body.state || '').trim();
    const postal_code = String(body.postal_code || '').trim();
    const country = String(body.country || '').trim();
    const notes = String(body.notes || '').trim();
    const payment_method = 'Cash on Delivery';
    const items = Array.isArray(body.items) ? body.items : [];

    // Validation
    if (!customer_name || customer_name.length > 120) {
      return json(response, 400, { error: 'Please enter a valid customer name.' });
    }
    if (!email || email.length > 254 || !/^[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9.-]+\.[A-Z]{2,}$/i.test(email)) {
      return json(response, 400, { error: 'Please enter a valid email address.' });
    }
    const digitsOnly = phone.replace(/\D/g, '');
    if (!phone || phone.length > 30 || digitsOnly.length < 10) {
      return json(response, 400, { error: 'Please enter a valid phone number with at least 10 digits.' });
    }
    if (!address || address.length > 300) {
      return json(response, 400, { error: 'Please enter a valid delivery address.' });
    }
    if (!city || city.length > 100 || !state || state.length > 100 || !country || country.length > 100) {
      return json(response, 400, { error: 'Please provide valid city, province, and country.' });
    }
    if (!items.length || items.length > 10) {
      return json(response, 400, { error: 'Your cart must contain between 1 and 10 items.' });
    }

    // Fetch active sale settings and products catalog in parallel
    const headers = {
      apikey: serviceRoleKey,
      Authorization: `Bearer ${serviceRoleKey}`,
      'Content-Type': 'application/json'
    };

    const [saleRes, prodRes] = await Promise.all([
      fetch(`${supabaseUrl}/rest/v1/sale_settings?id=eq.active&select=*`, { headers, cache: 'no-store' }),
      fetch(`${supabaseUrl}/rest/v1/products?select=*`, { headers, cache: 'no-store' })
    ]);

    let sale = null;
    if (saleRes.ok) {
      const sales = await saleRes.json().catch(() => []);
      sale = sales[0] || null;
    }

    let dbProducts = [];
    if (prodRes.ok) {
      dbProducts = await prodRes.json().catch(() => []);
    }

    // Build unified catalog
    const catalogMap = new Map();
    // 1. Defaults
    DEFAULT_PRODUCTS.forEach(p => catalogMap.set(p.id, { ...p }));
    // 2. Custom products stored in sale_settings
    const customFromSale = sale?.custom_prices?.__custom_products;
    if (Array.isArray(customFromSale)) {
      customFromSale.forEach(cp => {
        if (cp?.id) {
          catalogMap.set(cp.id, {
            id: cp.id,
            title: cp.title || cp.id.toUpperCase(),
            price: Number(cp.price) || 2499,
            category: cp.category || 'FOR HIM',
            image: cp.image || '/assets/dark-collection.webp'
          });
        }
      });
    }
    // 3. Products table from database
    if (Array.isArray(dbProducts)) {
      dbProducts.forEach(dp => {
        if (dp?.id) {
          catalogMap.set(dp.id, {
            id: dp.id,
            title: dp.title || dp.id.toUpperCase(),
            price: Number(dp.price) || 2499,
            category: dp.category || 'FOR HIM',
            image: dp.image || '/assets/dark-collection.webp'
          });
        }
      });
    }

    // Determine if sale is active
    let isSaleActive = false;
    if (sale && sale.is_active === true) {
      const now = Date.now();
      const startMs = sale.start_date ? new Date(sale.start_date).getTime() : NaN;
      const endMs = sale.end_date ? new Date(sale.end_date).getTime() : NaN;
      const updatedMs = sale.updated_at ? new Date(sale.updated_at).getTime() : NaN;

      // Stale schedule safety: if admin saved/updated after leftover end_date expired
      let scheduleExpired = false;
      if (Number.isFinite(endMs) && endMs < now) {
        if (Number.isFinite(updatedMs) && updatedMs > endMs) {
          scheduleExpired = false;
        } else {
          scheduleExpired = true;
        }
      }
      let schedulePending = false;
      if (Number.isFinite(startMs) && startMs > now) {
        schedulePending = true;
      }
      isSaleActive = !scheduleExpired && !schedulePending;
    }

    // Calculate unit prices and validate items
    const validatedItems = [];
    let orderTotal = 0;

    for (const item of items) {
      const pid = String(item.product_id || '').trim();
      const qty = Math.max(1, Math.min(99, Number(item.quantity) || 1));
      const prod = catalogMap.get(pid);
      if (!prod) {
        return json(response, 400, { error: `Product "${pid}" is not available in the catalog.` });
      }

      let unitPrice = Number(prod.price) || 0;

      if (isSaleActive) {
        const inScope = (
          sale.target_type === 'all' ||
          (sale.target_type === 'category' && sale.target_category === prod.category) ||
          (sale.target_type === 'custom' && Array.isArray(sale.target_product_ids) && sale.target_product_ids.includes(pid))
        );

        // Explicit custom price takes priority
        const customPriceVal = sale?.custom_prices ? Number(sale.custom_prices[pid]) : NaN;
        if (Number.isFinite(customPriceVal) && customPriceVal > 0 && customPriceVal < unitPrice) {
          unitPrice = customPriceVal;
        } else if (inScope && Number(sale.discount_percentage) > 0) {
          const discount = Math.max(0, Math.min(100, Number(sale.discount_percentage)));
          unitPrice = Math.round(prod.price * (1 - (discount / 100)));
        }
      }

      orderTotal += unitPrice * qty;
      validatedItems.push({
        product_id: pid,
        product_name: prod.title,
        product_image: prod.image,
        size_ml: 50,
        quantity: qty,
        unit_price: unitPrice
      });
    }

    // Insert order into public.orders
    const orderPayload = {
      customer_name,
      email,
      phone,
      address,
      city,
      state,
      postal_code,
      country,
      notes,
      payment_method,
      total_amount: orderTotal,
      status: 'pending'
    };

    const createOrderRes = await fetch(`${supabaseUrl}/rest/v1/orders`, {
      method: 'POST',
      headers: {
        ...headers,
        Prefer: 'return=representation'
      },
      body: JSON.stringify(orderPayload)
    });

    if (!createOrderRes.ok) {
      const errText = await createOrderRes.text().catch(() => '');
      console.error('Failed to insert order into Supabase:', createOrderRes.status, errText);
      return json(response, 500, { error: 'Unable to save order. Please try again.' });
    }

    const createdOrderRows = await createOrderRes.json();
    const createdOrder = Array.isArray(createdOrderRows) ? createdOrderRows[0] : createdOrderRows;

    if (!createdOrder?.id) {
      return json(response, 500, { error: 'Order was created without an ID.' });
    }

    // Insert order items into public.order_items
    const orderItemsPayload = validatedItems.map(vi => ({
      order_id: createdOrder.id,
      product_name: vi.product_name,
      product_image: vi.product_image,
      size_ml: vi.size_ml,
      quantity: vi.quantity,
      unit_price: vi.unit_price
    }));

    const createItemsRes = await fetch(`${supabaseUrl}/rest/v1/order_items`, {
      method: 'POST',
      headers: {
        ...headers,
        Prefer: 'return=minimal'
      },
      body: JSON.stringify(orderItemsPayload)
    });

    if (!createItemsRes.ok) {
      console.warn('Order items insert notice:', createItemsRes.status, await createItemsRes.text().catch(() => ''));
    }

    // Trigger owner order notification email asynchronously in the background
    const siteUrl = (process.env.SITE_URL || 'https://www.wjnoir.store').replace(/\/$/, '');
    fetch(`${siteUrl}/api/new-order-email`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        orderId: createdOrder.id,
        orderNumber: createdOrder.order_number,
        customerEmail: email,
        mode: 'auto'
      })
    }).catch(err => {
      console.error('Failed to trigger owner email notification:', err.message);
    });

    return json(response, 200, {
      order_id: createdOrder.id,
      order_number: createdOrder.order_number,
      total_amount: createdOrder.total_amount
    });

  } catch (error) {
    console.error('Error in create-order endpoint:', error);
    return json(response, 500, { error: error.message || 'Internal server error placing order.' });
  }
};
