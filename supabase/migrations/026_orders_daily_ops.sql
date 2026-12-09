-- Nakhat Al Biryani: orders, coupons, daily ops, shift close, expenses, staff roles, push subscriptions
-- Version: 026
-- Date: 2026-12-09
--
-- Ported from the warda-shamya template migrations 019-041 for the self-hosted Postgres behind
-- api.bryani.engazqr.com. Runs as the app role (bryani_app), which cannot alter postgres-owned
-- tables, so:
--   * products / delivery_locations / existing settings rows are left untouched;
--   * order RPCs read products through public.order_products, which supplies NULL/default values
--     for template columns this catalog does not have (name_fr, size flags, price_per_kg, ...);
--   * delivery_locations.minimum_order is read via to_jsonb() so it works with or without the column;
--   * customer items may carry size_code, priced from public.product_sizes;
--   * auth.users foreign keys and the auth.users signup trigger are omitted.
-- Must run inside a single transaction.

SELECT set_config(
  'request.jwt.claim.sub',
  COALESCE((SELECT id::text FROM auth.users ORDER BY created_at LIMIT 1), ''),
  true
);

DO $$
DECLARE
  v_spec text[] := ARRAY[
    'name_fr', 'NULL::varchar',
    'name_nl', 'NULL::varchar',
    'has_size_options', 'false',
    'price_medium', 'NULL::numeric',
    'price_family', 'NULL::numeric',
    'size_small_enabled', 'true',
    'size_medium_enabled', 'false',
    'size_large_enabled', 'true',
    'size_family_enabled', 'false',
    'price_per_kg', 'NULL::numeric',
    'weight_options_g', 'NULL::integer[]'
  ];
  v_cols text := '';
  i integer;
BEGIN
  FOR i IN 1..array_length(v_spec, 1) BY 2 LOOP
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'products' AND column_name = v_spec[i]
    ) THEN
      v_cols := v_cols || format(', %s AS %I', v_spec[i + 1], v_spec[i]);
    END IF;
  END LOOP;
  EXECUTE 'DROP VIEW IF EXISTS public.order_products';
  EXECUTE 'CREATE VIEW public.order_products WITH (security_invoker = true) AS SELECT p.*'
    || v_cols || ' FROM public.products p';
END
$$;

REVOKE ALL ON public.order_products FROM PUBLIC, anon, authenticated;


-- ===== from warda-shamya 019_orders.sql =====

-- Kitchen order board: persist customer checkouts for staff realtime
-- Version: 019
-- Date: 2026-08-15
-- Feature flag dashboard_orders defaults to false (enable per-restaurant via service role).

CREATE SEQUENCE IF NOT EXISTS public.order_number_seq START WITH 1 INCREMENT BY 1;

CREATE TABLE IF NOT EXISTS public.orders (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  order_number VARCHAR(32) NOT NULL UNIQUE,
  status VARCHAR(20) NOT NULL DEFAULT 'new',
  dining_mode VARCHAR(20) NOT NULL,
  fulfillment_type VARCHAR(20),
  table_number VARCHAR(50),
  customer_name VARCHAR(200) NOT NULL,
  customer_phone VARCHAR(40),
  delivery_address TEXT,
  notes TEXT,
  subtotal NUMERIC(10, 2) NOT NULL,
  tax NUMERIC(10, 2) NOT NULL DEFAULT 0,
  service NUMERIC(10, 2) NOT NULL DEFAULT 0,
  total NUMERIC(10, 2) NOT NULL,
  currency VARCHAR(8) NOT NULL DEFAULT 'EGP',
  whatsapp_sent BOOLEAN NOT NULL DEFAULT false,
  locale VARCHAR(8) NOT NULL DEFAULT 'en',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT orders_status_check CHECK (
    status IN ('new', 'preparing', 'ready', 'completed', 'cancelled')
  ),
  CONSTRAINT orders_dining_mode_check CHECK (dining_mode IN ('dining', 'takeaway')),
  CONSTRAINT orders_fulfillment_check CHECK (
    fulfillment_type IS NULL OR fulfillment_type IN ('pickup', 'delivery')
  ),
  CONSTRAINT orders_locale_check CHECK (locale IN ('en', 'ar', 'fr', 'nl')),
  CONSTRAINT orders_money_check CHECK (
    subtotal >= 0 AND tax >= 0 AND service >= 0 AND total >= 0
  )
);

CREATE INDEX IF NOT EXISTS idx_orders_status_created ON public.orders (status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_orders_created ON public.orders (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_orders_whatsapp_sent ON public.orders (whatsapp_sent)
  WHERE whatsapp_sent = false;

CREATE TABLE IF NOT EXISTS public.order_items (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  product_id UUID REFERENCES public.products(id) ON DELETE SET NULL,
  name_ar VARCHAR(255) NOT NULL,
  name_en VARCHAR(255) NOT NULL,
  name_fr VARCHAR(255),
  name_nl VARCHAR(255),
  quantity INTEGER NOT NULL,
  unit_price NUMERIC(10, 2) NOT NULL,
  size_option VARCHAR(16),
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT order_items_quantity_check CHECK (quantity >= 1 AND quantity <= 99),
  CONSTRAINT order_items_unit_price_check CHECK (unit_price >= 0),
  CONSTRAINT order_items_size_check CHECK (
    size_option IS NULL OR size_option IN ('small', 'large')
  )
);

CREATE INDEX IF NOT EXISTS idx_order_items_order ON public.order_items (order_id);

CREATE TABLE IF NOT EXISTS public.order_place_attempts (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  phone_key TEXT,
  ip_key TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_order_place_attempts_phone
  ON public.order_place_attempts (phone_key, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_order_place_attempts_ip
  ON public.order_place_attempts (ip_key, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_order_place_attempts_created
  ON public.order_place_attempts (created_at);

DROP TRIGGER IF EXISTS update_orders_updated_at ON public.orders;

CREATE TRIGGER update_orders_updated_at
  BEFORE UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  NEW.table_number := OLD.table_number;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.notes := OLD.notes;
  NEW.subtotal := OLD.subtotal;
  NEW.tax := OLD.tax;
  NEW.service := OLD.service;
  NEW.total := OLD.total;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS protect_orders_immutable ON public.orders;

CREATE TRIGGER protect_orders_immutable
  BEFORE UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.protect_order_immutable_fields();

CREATE OR REPLACE FUNCTION public.notify_new_order()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  BEGIN
    INSERT INTO public.notifications (type, title, message, data)
    VALUES (
      'new_order',
      'New order ' || NEW.order_number,
      NEW.customer_name,
      jsonb_build_object(
        'order_id', NEW.id,
        'order_number', NEW.order_number,
        'total', NEW.total,
        'dining_mode', NEW.dining_mode
      )
    );
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS orders_notify_new ON public.orders;

CREATE TRIGGER orders_notify_new
  AFTER INSERT ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.notify_new_order();

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULLIF(btrim(COALESCE(payload->>'delivery_address', '')), '');
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_address IS NULL THEN
    RAISE EXCEPTION 'address_required';
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_apply_tax THEN
    v_tax := round(v_subtotal * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_subtotal * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_subtotal + v_tax + v_service, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, notes,
    subtotal, tax, service, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_notes,
    v_subtotal, v_tax, v_service, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.notify_new_order() FROM PUBLIC;

REVOKE ALL ON FUNCTION public.protect_order_immutable_fields() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;

ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.order_place_attempts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Staff select orders" ON public.orders;

CREATE POLICY "Staff select orders"
  ON public.orders FOR SELECT
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff update orders" ON public.orders;

CREATE POLICY "Staff update orders"
  ON public.orders FOR UPDATE
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL)
  WITH CHECK ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff select order_items" ON public.order_items;

CREATE POLICY "Staff select order_items"
  ON public.order_items FOR SELECT
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

GRANT SELECT, UPDATE ON public.orders TO authenticated;

GRANT SELECT ON public.order_items TO authenticated;

INSERT INTO public.settings (key, value)
VALUES (
  'features',
  '{"ai_product_images": false, "dashboard_orders": false, "order_prefix": "ORD"}'::jsonb
)
ON CONFLICT (key) DO UPDATE
SET value = public.settings.value
  || jsonb_build_object(
    'dashboard_orders',
    COALESCE((public.settings.value->>'dashboard_orders')::boolean, false)
  )
  || CASE
    WHEN public.settings.value ? 'order_prefix' THEN '{}'::jsonb
    ELSE jsonb_build_object('order_prefix', 'ORD')
  END,
  updated_at = now();


-- ===== from warda-shamya 020_order_staff_acknowledged.sql =====

-- Kitchen order board: staff acknowledgement for persistent ring alerts
-- Version: 020
-- Date: 2026-08-15

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS staff_acknowledged_at TIMESTAMPTZ NULL;

CREATE INDEX IF NOT EXISTS idx_orders_new_unacknowledged
  ON public.orders (status, staff_acknowledged_at)
  WHERE status = 'new';

COMMENT ON COLUMN public.orders.staff_acknowledged_at IS
  'When kitchen staff acknowledged a new order (stops ring alert).';


-- ===== from warda-shamya 021_orders_delete.sql =====

-- Kitchen order board: staff hard delete (single + date range)
-- Version: 021
-- Date: 2026-08-15

DROP POLICY IF EXISTS "Staff delete orders" ON public.orders;

CREATE POLICY "Staff delete orders"
  ON public.orders FOR DELETE
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

GRANT DELETE ON public.orders TO authenticated;

CREATE OR REPLACE FUNCTION public.delete_orders_in_range(
  p_from timestamptz,
  p_to timestamptz,
  p_statuses text[] DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_deleted_ids uuid[];
  v_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthorized';
  END IF;

  IF p_from > p_to THEN
    RAISE EXCEPTION 'invalid_range';
  END IF;

  WITH deleted AS (
    DELETE FROM public.orders
    WHERE created_at >= p_from
      AND created_at < p_to + interval '1 day'
      AND (
        p_statuses IS NULL
        OR cardinality(p_statuses) = 0
        OR status = ANY (p_statuses)
      )
    RETURNING id
  )
  SELECT coalesce(array_agg(id), '{}'), count(*)::integer
  INTO v_deleted_ids, v_count
  FROM deleted;

  IF v_count > 0 THEN
    DELETE FROM public.notifications
    WHERE type = 'new_order'
      AND (data->>'order_id')::uuid = ANY (v_deleted_ids);
  END IF;

  RETURN jsonb_build_object('deleted_count', coalesce(v_count, 0));
END;
$$;

REVOKE ALL ON FUNCTION public.delete_orders_in_range(timestamptz, timestamptz, text[]) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.delete_orders_in_range(timestamptz, timestamptz, text[]) TO authenticated;


-- ===== from warda-shamya 022_coupons.sql =====

-- Checkout coupons: one code per order, server-side evaluation
-- Version: 022
-- Date: 2026-08-21
-- Feature flag settings.features.coupons defaults to false (enable per-restaurant).
-- Coupons table is NOT granted to anon. Preview + apply go through RPCs only.

CREATE TABLE IF NOT EXISTS public.coupons (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  code VARCHAR(32) NOT NULL,
  discount_type VARCHAR(16) NOT NULL,
  discount_value NUMERIC(10, 2) NOT NULL,
  min_subtotal NUMERIC(10, 2) NOT NULL DEFAULT 0,
  max_discount NUMERIC(10, 2),
  starts_at TIMESTAMPTZ,
  ends_at TIMESTAMPTZ,
  max_redemptions INTEGER,
  per_phone_limit INTEGER NOT NULL DEFAULT 1,
  is_active BOOLEAN NOT NULL DEFAULT true,
  redeemed_count INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT coupons_code_unique UNIQUE (code),
  CONSTRAINT coupons_code_format_check CHECK (code ~ '^[A-Z0-9][A-Z0-9_-]{1,31}$'),
  CONSTRAINT coupons_type_check CHECK (discount_type IN ('percentage', 'fixed')),
  CONSTRAINT coupons_value_check CHECK (
    discount_value > 0
    AND (
      (discount_type = 'percentage' AND discount_value <= 100)
      OR discount_type = 'fixed'
    )
  ),
  CONSTRAINT coupons_min_subtotal_check CHECK (min_subtotal >= 0),
  CONSTRAINT coupons_max_discount_check CHECK (max_discount IS NULL OR max_discount >= 0),
  CONSTRAINT coupons_max_redemptions_check CHECK (max_redemptions IS NULL OR max_redemptions >= 1),
  CONSTRAINT coupons_per_phone_check CHECK (per_phone_limit >= 1),
  CONSTRAINT coupons_redeemed_check CHECK (redeemed_count >= 0),
  CONSTRAINT coupons_window_check CHECK (
    starts_at IS NULL OR ends_at IS NULL OR ends_at >= starts_at
  )
);

CREATE INDEX IF NOT EXISTS idx_coupons_active_window
  ON public.coupons (is_active, starts_at, ends_at);

CREATE TABLE IF NOT EXISTS public.coupon_redemptions (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  coupon_id UUID NOT NULL REFERENCES public.coupons(id) ON DELETE RESTRICT,
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  code_snapshot VARCHAR(32) NOT NULL,
  discount_amount NUMERIC(10, 2) NOT NULL,
  phone_key TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT coupon_redemptions_order_unique UNIQUE (order_id),
  CONSTRAINT coupon_redemptions_amount_check CHECK (discount_amount >= 0)
);

CREATE INDEX IF NOT EXISTS idx_coupon_redemptions_coupon
  ON public.coupon_redemptions (coupon_id);

CREATE INDEX IF NOT EXISTS idx_coupon_redemptions_phone
  ON public.coupon_redemptions (coupon_id, phone_key)
  WHERE phone_key IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.coupon_preview_attempts (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  phone_key TEXT,
  ip_key TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_coupon_preview_attempts_phone
  ON public.coupon_preview_attempts (phone_key, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_coupon_preview_attempts_ip
  ON public.coupon_preview_attempts (ip_key, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_coupon_preview_attempts_created
  ON public.coupon_preview_attempts (created_at);

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS coupon_id UUID REFERENCES public.coupons(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS coupon_code VARCHAR(32),
  ADD COLUMN IF NOT EXISTS discount_amount NUMERIC(10, 2) NOT NULL DEFAULT 0;

CREATE INDEX IF NOT EXISTS idx_orders_coupon_id
  ON public.orders (coupon_id)
  WHERE coupon_id IS NOT NULL;

ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_money_check;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_money_check CHECK (
    subtotal >= 0
    AND tax >= 0
    AND service >= 0
    AND discount_amount >= 0
    AND total >= 0
  );

DROP TRIGGER IF EXISTS update_coupons_updated_at ON public.coupons;

CREATE TRIGGER update_coupons_updated_at
  BEFORE UPDATE ON public.coupons
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE OR REPLACE FUNCTION public.normalize_coupon_code()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.code := upper(btrim(NEW.code));
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS coupons_normalize_code ON public.coupons;

CREATE TRIGGER coupons_normalize_code
  BEFORE INSERT OR UPDATE OF code ON public.coupons
  FOR EACH ROW EXECUTE FUNCTION public.normalize_coupon_code();

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  NEW.table_number := OLD.table_number;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.notes := OLD.notes;
  NEW.subtotal := OLD.subtotal;
  NEW.tax := OLD.tax;
  NEW.service := OLD.service;
  NEW.discount_amount := OLD.discount_amount;
  NEW.coupon_id := OLD.coupon_id;
  NEW.coupon_code := OLD.coupon_code;
  NEW.total := OLD.total;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.resolve_coupon_discount(
  p_code text,
  p_subtotal numeric,
  p_phone text,
  p_lock boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code text;
  v_coupon public.coupons%ROWTYPE;
  v_discount numeric := 0;
  v_phone_uses integer := 0;
BEGIN
  v_code := upper(btrim(COALESCE(p_code, '')));
  IF v_code = '' THEN
    RETURN jsonb_build_object('valid', false, 'error', 'invalid_coupon');
  END IF;

  IF p_lock THEN
    SELECT * INTO v_coupon
    FROM public.coupons
    WHERE code = v_code
    FOR UPDATE;
  ELSE
    SELECT * INTO v_coupon
    FROM public.coupons
    WHERE code = v_code;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('valid', false, 'error', 'invalid_coupon');
  END IF;

  IF v_coupon.is_active IS NOT TRUE THEN
    RETURN jsonb_build_object('valid', false, 'error', 'inactive');
  END IF;

  IF (v_coupon.starts_at IS NOT NULL AND now() < v_coupon.starts_at)
     OR (v_coupon.ends_at IS NOT NULL AND now() > v_coupon.ends_at) THEN
    RETURN jsonb_build_object('valid', false, 'error', 'expired');
  END IF;

  IF v_coupon.max_redemptions IS NOT NULL
     AND v_coupon.redeemed_count >= v_coupon.max_redemptions THEN
    RETURN jsonb_build_object('valid', false, 'error', 'usage_exhausted');
  END IF;

  IF p_subtotal < v_coupon.min_subtotal THEN
    RETURN jsonb_build_object(
      'valid', false,
      'error', 'min_order',
      'min_subtotal', v_coupon.min_subtotal
    );
  END IF;

  IF p_phone IS NOT NULL AND p_phone <> '' THEN
    SELECT count(*) INTO v_phone_uses
    FROM public.coupon_redemptions
    WHERE coupon_id = v_coupon.id
      AND phone_key = p_phone;
    IF v_phone_uses >= v_coupon.per_phone_limit THEN
      RETURN jsonb_build_object('valid', false, 'error', 'phone_limit');
    END IF;
  END IF;

  IF v_coupon.discount_type = 'percentage' THEN
    v_discount := round(p_subtotal * (v_coupon.discount_value / 100.0), 2);
  ELSE
    v_discount := round(v_coupon.discount_value, 2);
  END IF;

  IF v_coupon.max_discount IS NOT NULL THEN
    v_discount := least(v_discount, v_coupon.max_discount);
  END IF;

  v_discount := round(greatest(least(v_discount, p_subtotal), 0), 2);

  RETURN jsonb_build_object(
    'valid', true,
    'coupon_id', v_coupon.id,
    'code', v_coupon.code,
    'discount_type', v_coupon.discount_type,
    'discount_value', v_coupon.discount_value,
    'discount_amount', v_discount
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.preview_customer_coupon(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_coupon_code text;
  v_customer_phone text;
  v_client_ip text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_phone_count integer;
  v_ip_count integer;
  v_item_count integer;
  v_resolved jsonb;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object('valid', false, 'error', 'feature_disabled');
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.coupon_preview_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.coupon_preview_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 20 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.coupon_preview_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 30 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.coupon_preview_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  v_resolved := public.resolve_coupon_discount(v_coupon_code, v_subtotal, v_customer_phone, false);

  IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service, 2);

  RETURN jsonb_build_object(
    'valid', COALESCE((v_resolved->>'valid')::boolean, false),
    'error', v_resolved->>'error',
    'code', v_resolved->>'code',
    'discount_type', v_resolved->>'discount_type',
    'discount_value', (v_resolved->>'discount_value')::numeric,
    'discount_amount', v_discount,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'total', v_total
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULLIF(btrim(COALESCE(payload->>'delivery_address', '')), '');
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_address IS NULL THEN
    RAISE EXCEPTION 'address_required';
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.normalize_coupon_code() FROM PUBLIC;

REVOKE ALL ON FUNCTION public.resolve_coupon_discount(text, numeric, text, boolean) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.preview_customer_coupon(jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.protect_order_immutable_fields() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.preview_customer_coupon(jsonb) TO anon, authenticated;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;

ALTER TABLE public.coupons ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.coupon_redemptions ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.coupon_preview_attempts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Staff select coupons" ON public.coupons;

CREATE POLICY "Staff select coupons"
  ON public.coupons FOR SELECT
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff insert coupons" ON public.coupons;

CREATE POLICY "Staff insert coupons"
  ON public.coupons FOR INSERT
  TO authenticated
  WITH CHECK ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff update coupons" ON public.coupons;

CREATE POLICY "Staff update coupons"
  ON public.coupons FOR UPDATE
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL)
  WITH CHECK ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff delete coupons" ON public.coupons;

CREATE POLICY "Staff delete coupons"
  ON public.coupons FOR DELETE
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff select coupon_redemptions" ON public.coupon_redemptions;

CREATE POLICY "Staff select coupon_redemptions"
  ON public.coupon_redemptions FOR SELECT
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.coupons TO authenticated;

GRANT SELECT ON public.coupon_redemptions TO authenticated;

INSERT INTO public.settings (key, value)
VALUES (
  'features',
  '{"coupons": false}'::jsonb
)
ON CONFLICT (key) DO UPDATE
SET value = public.settings.value
  || jsonb_build_object(
    'coupons',
    COALESCE((public.settings.value->>'coupons')::boolean, false)
  ),
  updated_at = now();


-- ===== from warda-shamya 023_customer_order_status.sql =====

-- Guest kitchen status: narrow dual-key lookup. Does not open orders to public SELECT.
-- Version: 023
-- Date: 2026-08-22

CREATE OR REPLACE FUNCTION public.get_customer_order_status(
  p_order_number text,
  p_phone text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_want_number text;
  v_entered text;
  v_stored text;
  v_tail integer;
  v_order_number text;
  v_status text;
  v_updated_at timestamptz;
  v_dining_mode text;
  v_match boolean := false;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RETURN NULL;
  END IF;

  v_want_number := upper(regexp_replace(btrim(COALESCE(p_order_number, '')), '\s+', '', 'g'));
  v_entered := regexp_replace(COALESCE(p_phone, ''), '[^0-9]', '', 'g');

  IF v_want_number = '' OR char_length(v_entered) < 8 THEN
    RETURN NULL;
  END IF;

  SELECT
    o.order_number,
    o.status,
    o.updated_at,
    o.dining_mode,
    regexp_replace(COALESCE(o.customer_phone, ''), '[^0-9]', '', 'g')
  INTO
    v_order_number,
    v_status,
    v_updated_at,
    v_dining_mode,
    v_stored
  FROM public.orders o
  WHERE upper(regexp_replace(o.order_number, '\s+', '', 'g')) = v_want_number
  LIMIT 1;

  IF v_order_number IS NULL OR v_stored = '' THEN
    RETURN NULL;
  END IF;

  IF v_stored = v_entered THEN
    v_match := true;
  ELSIF char_length(v_stored) >= 8 AND char_length(v_entered) >= 8 THEN
    v_tail := least(9, char_length(v_stored), char_length(v_entered));
    v_match := right(v_stored, v_tail) = right(v_entered, v_tail);
  ELSE
    v_match := v_stored LIKE ('%' || v_entered) OR v_entered LIKE ('%' || v_stored);
  END IF;

  IF NOT v_match THEN
    RETURN NULL;
  END IF;

  RETURN jsonb_build_object(
    'order_number', v_order_number,
    'status', v_status,
    'updated_at', v_updated_at,
    'dining_mode', v_dining_mode
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_order_status(text, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.get_customer_order_status(text, text) TO anon, authenticated;

COMMENT ON FUNCTION public.get_customer_order_status(text, text) IS
  'Returns order_number, status, updated_at, dining_mode only when both ticket number and customer phone match. No public SELECT on orders.';


-- ===== from warda-shamya 024_order_delivery_fee.sql =====

-- Per-order staff delivery fee. Not a coupon and not restaurant service %.
-- Version: 024
-- Date: 2026-08-23
-- Staff UPDATE already allowed. Trigger recomputes total when delivery_fee changes.
-- place_customer_order always inserts delivery_fee = 0 (client cannot set it).

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_fee NUMERIC(10, 2) NOT NULL DEFAULT 0;

ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_money_check;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_money_check CHECK (
    subtotal >= 0
    AND tax >= 0
    AND service >= 0
    AND discount_amount >= 0
    AND delivery_fee >= 0
    AND total >= 0
  );

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  NEW.table_number := OLD.table_number;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.notes := OLD.notes;
  NEW.subtotal := OLD.subtotal;
  NEW.tax := OLD.tax;
  NEW.service := OLD.service;
  NEW.discount_amount := OLD.discount_amount;
  NEW.coupon_id := OLD.coupon_id;
  NEW.coupon_code := OLD.coupon_code;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;

  IF NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee THEN
    NEW.delivery_fee := round(greatest(least(COALESCE(NEW.delivery_fee, 0), 99999.99), 0), 2);
    NEW.total := round(
      OLD.subtotal - OLD.discount_amount + OLD.tax + OLD.service + NEW.delivery_fee,
      2
    );
  ELSE
    NEW.delivery_fee := OLD.delivery_fee;
    NEW.total := OLD.total;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULLIF(btrim(COALESCE(payload->>'delivery_address', '')), '');
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_address IS NULL THEN
    RAISE EXCEPTION 'address_required';
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    0, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', 0,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.protect_order_immutable_fields() FROM PUBLIC;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;

COMMENT ON COLUMN public.orders.delivery_fee IS
  'Staff-entered delivery fee. Customer checkout always inserts 0. Trigger recomputes total.';


-- ===== from warda-shamya 025_delivery_locations.sql =====

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_location_id UUID REFERENCES public.delivery_locations(id) ON DELETE SET NULL;

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  NEW.table_number := OLD.table_number;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.delivery_location_id := OLD.delivery_location_id;
  NEW.notes := OLD.notes;
  NEW.subtotal := OLD.subtotal;
  NEW.tax := OLD.tax;
  NEW.service := OLD.service;
  NEW.discount_amount := OLD.discount_amount;
  NEW.coupon_id := OLD.coupon_id;
  NEW.coupon_code := OLD.coupon_code;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;

  IF NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee THEN
    NEW.delivery_fee := round(greatest(least(COALESCE(NEW.delivery_fee, 0), 99999.99), 0), 2);
    NEW.total := round(
      OLD.subtotal - OLD.discount_amount + OLD.tax + OLD.service + NEW.delivery_fee,
      2
    );
  ELSE
    NEW.delivery_fee := OLD.delivery_fee;
    NEW.total := OLD.total;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.protect_order_immutable_fields() FROM PUBLIC;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;

COMMENT ON COLUMN public.orders.delivery_location_id IS 'FK to delivery_locations at order time; fee resolved server-side.';


-- ===== from warda-shamya 026_place_staff_order.sql =====

-- Staff POS: authenticated place_staff_order (no customer rate limits)
-- Version: 026
-- Date: 2026-09-16
-- Hettsamaka only. Server-prices items including kilo weights, delivery, coupons.

ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS weight_grams INTEGER;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'order_items_weight_grams_check'
  ) THEN
    ALTER TABLE public.order_items
      ADD CONSTRAINT order_items_weight_grams_check
      CHECK (weight_grams IS NULL OR (weight_grams >= 1 AND weight_grams <= 10000));
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.place_staff_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_coupon_code text;
  v_qty integer;
  v_size text;
  v_weight integer;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_rec record;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_rec IN
    SELECT
      e.value AS item,
      p.id AS product_id,
      p.name_ar,
      p.name_en,
      p.name_fr,
      p.name_nl,
      p.dining_price,
      p.takeaway_price,
      p.has_size_options,
      p.price_per_kg,
      p.is_available
    FROM jsonb_array_elements(payload->'items') WITH ORDINALITY AS e(value, ordinality)
    LEFT JOIN public.order_products p
      ON p.id = CASE
        WHEN (e.value->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (e.value->>'product_id')::uuid
        ELSE NULL
      END
    ORDER BY e.ordinality
  LOOP
    v_qty := COALESCE((v_rec.item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_rec.item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    BEGIN
      v_weight := NULLIF((v_rec.item->>'weight_grams')::integer, 0);
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'invalid_payload';
    END;

    IF v_weight IS NOT NULL AND (v_weight < 1 OR v_weight > 10000) THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    IF v_rec.product_id IS NULL OR v_rec.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_rec.item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_weight IS NOT NULL AND v_rec.price_per_kg IS NOT NULL THEN
      v_unit := round(v_rec.price_per_kg * v_weight / 1000.0);
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_rec.dining_price;
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_rec.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_rec.takeaway_price;
    ELSE
      v_unit := v_rec.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_rec.product_id,
        'name_ar', v_rec.name_ar,
        'name_en', v_rec.name_en,
        'name_fr', v_rec.name_fr,
        'name_nl', v_rec.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'weight_grams', v_weight,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, true, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, weight_grams, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.weight_grams,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    weight_grams integer,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.place_staff_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_staff_order(jsonb) TO authenticated;

COMMENT ON FUNCTION public.place_staff_order(jsonb) IS
  'Dashboard POS: authenticated staff create a kitchen ticket. Prices from products JOIN; never trust client totals.';


-- ===== from warda-shamya 027_shift_closes.sql =====

-- Shift close snapshots for daily ops handoff
-- Version: 027
-- Date: 2026-09-17

CREATE TABLE IF NOT EXISTS public.shift_closes (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  closed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  closed_by UUID,
  period_start TIMESTAMPTZ NOT NULL,
  period_end TIMESTAMPTZ NOT NULL,
  snapshot JSONB NOT NULL,
  notes TEXT
);

CREATE INDEX IF NOT EXISTS idx_shift_closes_closed_at ON public.shift_closes (closed_at DESC);

ALTER TABLE public.shift_closes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Staff select shift_closes" ON public.shift_closes;

CREATE POLICY "Staff select shift_closes"
  ON public.shift_closes FOR SELECT
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff insert shift_closes" ON public.shift_closes;

CREATE POLICY "Staff insert shift_closes"
  ON public.shift_closes FOR INSERT
  TO authenticated
  WITH CHECK ((select auth.uid()) IS NOT NULL);

GRANT SELECT, INSERT ON public.shift_closes TO authenticated;


-- ===== from warda-shamya 028_delivery_location_min_order.sql =====

CREATE OR REPLACE FUNCTION public.get_top_selling_products(p_days integer DEFAULT 30, p_limit integer DEFAULT 5)
RETURNS TABLE (
  product_id uuid,
  total_quantity bigint,
  name_en text,
  name_ar text,
  name_fr text,
  name_nl text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    oi.product_id,
    SUM(oi.quantity)::bigint AS total_quantity,
    p.name_en,
    p.name_ar,
    p.name_fr,
    p.name_nl
  FROM public.order_items oi
  INNER JOIN public.orders o ON o.id = oi.order_id
  INNER JOIN public.order_products p ON p.id = oi.product_id
  WHERE o.status <> 'cancelled'
    AND o.created_at >= now() - make_interval(days => GREATEST(COALESCE(p_days, 30), 1))
  GROUP BY oi.product_id, p.name_en, p.name_ar, p.name_fr, p.name_nl
  ORDER BY total_quantity DESC, p.name_en ASC
  LIMIT GREATEST(COALESCE(p_limit, 5), 1);
$$;

REVOKE ALL ON FUNCTION public.get_top_selling_products(integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.get_top_selling_products(integer, integer) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.place_staff_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_coupon_code text;
  v_qty integer;
  v_size text;
  v_weight integer;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_rec record;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_rec IN
    SELECT
      e.value AS item,
      p.id AS product_id,
      p.name_ar,
      p.name_en,
      p.name_fr,
      p.name_nl,
      p.dining_price,
      p.takeaway_price,
      p.has_size_options,
      p.price_per_kg,
      p.is_available
    FROM jsonb_array_elements(payload->'items') WITH ORDINALITY AS e(value, ordinality)
    LEFT JOIN public.order_products p
      ON p.id = CASE
        WHEN (e.value->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (e.value->>'product_id')::uuid
        ELSE NULL
      END
    ORDER BY e.ordinality
  LOOP
    v_qty := COALESCE((v_rec.item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_rec.item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    BEGIN
      v_weight := NULLIF((v_rec.item->>'weight_grams')::integer, 0);
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'invalid_payload';
    END;

    IF v_weight IS NOT NULL AND (v_weight < 1 OR v_weight > 10000) THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    IF v_rec.product_id IS NULL OR v_rec.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_rec.item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_weight IS NOT NULL AND v_rec.price_per_kg IS NOT NULL THEN
      v_unit := round(v_rec.price_per_kg * v_weight / 1000.0);
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_rec.dining_price;
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_rec.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_rec.takeaway_price;
    ELSE
      v_unit := v_rec.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_rec.product_id,
        'name_ar', v_rec.name_ar,
        'name_en', v_rec.name_en,
        'name_fr', v_rec.name_fr,
        'name_nl', v_rec.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'weight_grams', v_weight,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, true, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, weight_grams, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.weight_grams,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    weight_grams integer,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.place_staff_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_staff_order(jsonb) TO authenticated;


-- ===== from warda-shamya 029_accepting_orders.sql =====

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  IF COALESCE((v_restaurant->>'accepting_orders')::boolean, true) IS NOT TRUE THEN
    RAISE EXCEPTION 'orders_closed';
  END IF;

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'invalid_coupon';
    END IF;

    v_resolved := public.resolve_coupon_discount(
      v_coupon_code, v_subtotal, v_customer_phone, true
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;

    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
    v_coupon_id := (v_resolved->>'coupon_id')::uuid;
    v_coupon_code := v_resolved->>'code';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF v_coupon_id IS NOT NULL THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    ) VALUES (
      v_coupon_id, v_order_id, v_coupon_code, v_discount, v_customer_phone
    );

    UPDATE public.coupons
    SET redeemed_count = redeemed_count + 1
    WHERE id = v_coupon_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;


-- ===== from warda-shamya 030_tier2_ops_settings.sql =====

-- Tier 2 ops: auto kitchen print + ready WhatsApp settings, ready notification tracking
-- Version: 030
-- Date: 2026-09-17

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS ready_whatsapp_sent_at timestamptz;


-- ===== from warda-shamya 031_expenses.sql =====

-- Simple expenses ledger (hettsamaka tier 3)
-- Version: 031
-- Date: 2026-09-17

CREATE TABLE IF NOT EXISTS public.expenses (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  amount NUMERIC(12, 2) NOT NULL CHECK (amount >= 0),
  category TEXT NOT NULL,
  description TEXT,
  expense_date DATE NOT NULL DEFAULT CURRENT_DATE,
  created_by UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_expenses_expense_date ON public.expenses (expense_date DESC);

ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Staff select expenses" ON public.expenses;

CREATE POLICY "Staff select expenses"
  ON public.expenses FOR SELECT
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff insert expenses" ON public.expenses;

CREATE POLICY "Staff insert expenses"
  ON public.expenses FOR INSERT
  TO authenticated
  WITH CHECK ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff update expenses" ON public.expenses;

CREATE POLICY "Staff update expenses"
  ON public.expenses FOR UPDATE
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL)
  WITH CHECK ((select auth.uid()) IS NOT NULL);

DROP POLICY IF EXISTS "Staff delete expenses" ON public.expenses;

CREATE POLICY "Staff delete expenses"
  ON public.expenses FOR DELETE
  TO authenticated
  USING ((select auth.uid()) IS NOT NULL);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.expenses TO authenticated;


-- ===== from warda-shamya 032_staff_roles.sql =====

-- Staff roles for dashboard access control (hettsamaka tier 3)
-- Version: 032
-- Date: 2026-09-17

CREATE TABLE IF NOT EXISTS public.staff_profiles (
  user_id UUID PRIMARY KEY,
  role TEXT NOT NULL DEFAULT 'admin' CHECK (role IN ('admin', 'cashier')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.staff_profiles (user_id, role)
SELECT id, 'admin'
  FROM auth.users
ON CONFLICT (user_id) DO NOTHING;

ALTER TABLE public.staff_profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Staff read own profile" ON public.staff_profiles;

CREATE POLICY "Staff read own profile"
  ON public.staff_profiles FOR SELECT
  TO authenticated
  USING ((select auth.uid()) = user_id);

DROP POLICY IF EXISTS "Admin read all staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin read all staff profiles"
  ON public.staff_profiles FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.staff_profiles sp
      WHERE sp.user_id = (select auth.uid()) AND sp.role = 'admin'
    )
  );

DROP POLICY IF EXISTS "Admin manage staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin manage staff profiles"
  ON public.staff_profiles FOR INSERT
  TO authenticated
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.staff_profiles sp
      WHERE sp.user_id = (select auth.uid()) AND sp.role = 'admin'
    )
  );

DROP POLICY IF EXISTS "Admin update staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin update staff profiles"
  ON public.staff_profiles FOR UPDATE
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.staff_profiles sp
      WHERE sp.user_id = (select auth.uid()) AND sp.role = 'admin'
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.staff_profiles sp
      WHERE sp.user_id = (select auth.uid()) AND sp.role = 'admin'
    )
  );

DROP POLICY IF EXISTS "Admin delete staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin delete staff profiles"
  ON public.staff_profiles FOR DELETE
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.staff_profiles sp
      WHERE sp.user_id = (select auth.uid()) AND sp.role = 'admin'
    )
  );

GRANT SELECT, INSERT, UPDATE, DELETE ON public.staff_profiles TO authenticated;


-- ===== from warda-shamya 033_staff_profiles_rls_fix.sql =====

-- Fix staff_profiles RLS infinite recursion (500 on SELECT)
-- Version: 033
-- Date: 2026-09-17
--
-- Root cause: admin policies queried staff_profiles inside staff_profiles RLS checks.

CREATE OR REPLACE FUNCTION public.is_staff_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
      FROM public.staff_profiles
     WHERE user_id = (SELECT auth.uid())
       AND role = 'admin'
  );
$$;

REVOKE ALL ON FUNCTION public.is_staff_admin() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.is_staff_admin() TO authenticated;

-- Backfill any auth users missing a staff profile (e.g. created after migration 032).
INSERT INTO public.staff_profiles (user_id, role)
SELECT id, 'admin'
  FROM auth.users u
 WHERE NOT EXISTS (
   SELECT 1 FROM public.staff_profiles sp WHERE sp.user_id = u.id
 )
ON CONFLICT (user_id) DO NOTHING;

CREATE OR REPLACE FUNCTION public.ensure_staff_profile_on_signup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.staff_profiles (user_id, role)
  VALUES (NEW.id, 'admin')
  ON CONFLICT (user_id) DO NOTHING;
  RETURN NEW;
END;
$$;

DROP POLICY IF EXISTS "Admin read all staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin read all staff profiles"
  ON public.staff_profiles FOR SELECT
  TO authenticated
  USING (public.is_staff_admin());

DROP POLICY IF EXISTS "Admin manage staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin manage staff profiles"
  ON public.staff_profiles FOR INSERT
  TO authenticated
  WITH CHECK (public.is_staff_admin());

DROP POLICY IF EXISTS "Admin update staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin update staff profiles"
  ON public.staff_profiles FOR UPDATE
  TO authenticated
  USING (public.is_staff_admin())
  WITH CHECK (public.is_staff_admin());

DROP POLICY IF EXISTS "Admin delete staff profiles" ON public.staff_profiles;

CREATE POLICY "Admin delete staff profiles"
  ON public.staff_profiles FOR DELETE
  TO authenticated
  USING (public.is_staff_admin());


-- ===== from warda-shamya 034_push_subscriptions.sql =====

-- Web Push Phase B: staff push subscription storage
-- Version: 034
-- Date: 2026-09-18

CREATE TABLE IF NOT EXISTS public.push_subscriptions (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id UUID NOT NULL,
  endpoint TEXT NOT NULL,
  p256dh TEXT NOT NULL,
  auth TEXT NOT NULL,
  user_agent TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT push_subscriptions_endpoint_unique UNIQUE (endpoint)
);

CREATE INDEX IF NOT EXISTS idx_push_subscriptions_user_id
  ON public.push_subscriptions (user_id);

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users select own push subscriptions" ON public.push_subscriptions;

CREATE POLICY "Users select own push subscriptions"
  ON public.push_subscriptions FOR SELECT
  TO authenticated
  USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users insert own push subscriptions" ON public.push_subscriptions;

CREATE POLICY "Users insert own push subscriptions"
  ON public.push_subscriptions FOR INSERT
  TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users delete own push subscriptions" ON public.push_subscriptions;

CREATE POLICY "Users delete own push subscriptions"
  ON public.push_subscriptions FOR DELETE
  TO authenticated
  USING (user_id = (SELECT auth.uid()));

REVOKE ALL ON TABLE public.push_subscriptions FROM PUBLIC;

REVOKE ALL ON TABLE public.push_subscriptions FROM anon;

GRANT SELECT, INSERT, DELETE ON TABLE public.push_subscriptions TO authenticated;


-- ===== from warda-shamya 035_discount_engine_coupons.sql =====

-- Discount engine wire-up: automatic coupons + BOGO (SQL is source of truth)
-- Version: 035
-- Date: 2026-09-18
--
-- Stacking (mirrors src/lib/order/discount-engine.ts):
--   * Amounts from original eligible line prices; total capped at subtotal.
--   * Autos: non-stackable first, then higher amount; one exclusive may still
--     combine with later stackable rules.
--   * Guest code: invalid code fails closed. Non-stackable code blocks autos.
--     Stackable code combines only with stackable automatics.
--
-- Goldens (tests/unit/discount-engine.test.ts DISCOUNT_ENGINE_SQL_GOLDENS):
--   bogo-buy2-get1-qty3            => 10
--   fixed-order-15-on-40           => 15
--   tiered-bulk-two-stackable-pct  => 25
--   competing-line-exclusive-wins  => 8
--   code-exclusive-blocks-auto     => 5
--   code-stackable-plus-auto       => 15

ALTER TABLE public.coupons
  ADD COLUMN IF NOT EXISTS requires_code BOOLEAN NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS is_stackable BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS bogo_buy INTEGER,
  ADD COLUMN IF NOT EXISTS bogo_get INTEGER,
  ADD COLUMN IF NOT EXISTS min_quantity INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS product_ids UUID[];

ALTER TABLE public.coupons DROP CONSTRAINT IF EXISTS coupons_type_check;

ALTER TABLE public.coupons
  ADD CONSTRAINT coupons_type_check CHECK (discount_type IN ('percentage', 'fixed', 'bogo'));

ALTER TABLE public.coupons DROP CONSTRAINT IF EXISTS coupons_value_check;

ALTER TABLE public.coupons
  ADD CONSTRAINT coupons_value_check CHECK (
    discount_value > 0
    AND (
      (discount_type = 'percentage' AND discount_value <= 100)
      OR discount_type = 'fixed'
      OR discount_type = 'bogo'
    )
  );

ALTER TABLE public.coupons DROP CONSTRAINT IF EXISTS coupons_bogo_check;

ALTER TABLE public.coupons
  ADD CONSTRAINT coupons_bogo_check CHECK (
    (
      discount_type <> 'bogo'
      AND bogo_buy IS NULL
      AND bogo_get IS NULL
    )
    OR (
      discount_type = 'bogo'
      AND bogo_buy >= 1
      AND bogo_get >= 1
    )
  );

ALTER TABLE public.coupons DROP CONSTRAINT IF EXISTS coupons_min_quantity_check;

ALTER TABLE public.coupons
  ADD CONSTRAINT coupons_min_quantity_check CHECK (min_quantity >= 0);

CREATE INDEX IF NOT EXISTS idx_coupons_automatic_active
  ON public.coupons (is_active, requires_code)
  WHERE is_active IS TRUE AND requires_code IS FALSE;

ALTER TABLE public.coupon_redemptions DROP CONSTRAINT IF EXISTS coupon_redemptions_order_unique;

ALTER TABLE public.coupon_redemptions DROP CONSTRAINT IF EXISTS coupon_redemptions_order_coupon_unique;

ALTER TABLE public.coupon_redemptions
  ADD CONSTRAINT coupon_redemptions_order_coupon_unique UNIQUE (order_id, coupon_id);

CREATE OR REPLACE FUNCTION public.coupon_compute_amount(
  p_coupon public.coupons,
  p_lines jsonb,
  p_subtotal numeric
)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
DECLARE
  v_line jsonb;
  v_pid uuid;
  v_qty integer;
  v_unit numeric;
  v_entitled numeric := 0;
  v_qty_total integer := 0;
  v_units numeric[] := '{}';
  v_sorted numeric[];
  v_buy integer;
  v_get integer;
  v_free integer;
  v_amount numeric := 0;
  v_i integer;
BEGIN
  IF (p_coupon.starts_at IS NOT NULL AND now() < p_coupon.starts_at)
     OR (p_coupon.ends_at IS NOT NULL AND now() > p_coupon.ends_at) THEN
    RETURN 0;
  END IF;

  IF p_subtotal < p_coupon.min_subtotal THEN
    RETURN 0;
  END IF;

  FOR v_line IN SELECT value FROM jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb))
  LOOP
    BEGIN
      v_pid := (v_line->>'product_id')::uuid;
    EXCEPTION WHEN OTHERS THEN
      CONTINUE;
    END;

    IF p_coupon.product_ids IS NOT NULL
       AND cardinality(p_coupon.product_ids) > 0
       AND NOT (v_pid = ANY (p_coupon.product_ids)) THEN
      CONTINUE;
    END IF;

    v_qty := COALESCE((v_line->>'quantity')::integer, 0);
    v_unit := COALESCE((v_line->>'unit_price')::numeric, 0);
    IF v_qty < 1 THEN
      CONTINUE;
    END IF;

    v_entitled := v_entitled + (v_unit * v_qty);
    v_qty_total := v_qty_total + v_qty;
    IF p_coupon.discount_type = 'bogo' THEN
      v_units := v_units || array_fill(v_unit, ARRAY[v_qty]);
    END IF;
  END LOOP;

  IF COALESCE(p_coupon.min_quantity, 0) > 0 AND v_qty_total < p_coupon.min_quantity THEN
    RETURN 0;
  END IF;

  IF p_coupon.discount_type = 'percentage' THEN
    IF v_entitled <= 0 THEN RETURN 0; END IF;
    v_amount := round(v_entitled * (p_coupon.discount_value / 100.0), 2);
  ELSIF p_coupon.discount_type = 'fixed' THEN
    IF v_entitled <= 0 THEN RETURN 0; END IF;
    v_amount := round(LEAST(p_coupon.discount_value, v_entitled, p_subtotal), 2);
  ELSIF p_coupon.discount_type = 'bogo' THEN
    v_buy := GREATEST(COALESCE(p_coupon.bogo_buy, 1), 1);
    v_get := GREATEST(COALESCE(p_coupon.bogo_get, 1), 1);
    IF COALESCE(array_length(v_units, 1), 0) < (v_buy + v_get) THEN
      RETURN 0;
    END IF;
    SELECT array_agg(u ORDER BY u) INTO v_sorted FROM unnest(v_units) AS u;
    v_free := (COALESCE(array_length(v_sorted, 1), 0) / (v_buy + v_get)) * v_get;
    v_amount := 0;
    FOR v_i IN 1..v_free LOOP
      v_amount := v_amount + v_sorted[v_i];
    END LOOP;
    v_amount := round(v_amount, 2);
  ELSE
    RETURN 0;
  END IF;

  IF p_coupon.max_discount IS NOT NULL THEN
    v_amount := LEAST(v_amount, p_coupon.max_discount);
  END IF;

  RETURN round(
    GREATEST(LEAST(v_amount, p_subtotal, COALESCE(NULLIF(v_entitled, 0), p_subtotal)), 0),
    2
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.coupon_gate_error(
  p_coupon public.coupons,
  p_subtotal numeric,
  p_phone text
)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
DECLARE
  v_phone_uses integer := 0;
BEGIN
  IF p_coupon.is_active IS NOT TRUE THEN
    RETURN 'inactive';
  END IF;
  IF (p_coupon.starts_at IS NOT NULL AND now() < p_coupon.starts_at)
     OR (p_coupon.ends_at IS NOT NULL AND now() > p_coupon.ends_at) THEN
    RETURN 'expired';
  END IF;
  IF p_coupon.max_redemptions IS NOT NULL
     AND p_coupon.redeemed_count >= p_coupon.max_redemptions THEN
    RETURN 'usage_exhausted';
  END IF;
  IF p_subtotal < p_coupon.min_subtotal THEN
    RETURN 'min_order';
  END IF;
  IF p_phone IS NOT NULL AND p_phone <> '' THEN
    SELECT count(*) INTO v_phone_uses
    FROM public.coupon_redemptions
    WHERE coupon_id = p_coupon.id
      AND phone_key = p_phone;
    IF v_phone_uses >= p_coupon.per_phone_limit THEN
      RETURN 'phone_limit';
    END IF;
  END IF;
  RETURN NULL;
END;
$$;

DROP FUNCTION IF EXISTS public.resolve_coupon_discount(text, numeric, text, boolean);

CREATE OR REPLACE FUNCTION public.resolve_coupon_discount(
  p_code text,
  p_subtotal numeric,
  p_phone text,
  p_lock boolean,
  p_lines jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code text;
  v_coupon public.coupons%ROWTYPE;
  v_discount numeric := 0;
  v_error text;
BEGIN
  v_code := upper(btrim(COALESCE(p_code, '')));
  IF v_code = '' THEN
    RETURN jsonb_build_object('valid', false, 'error', 'invalid_coupon');
  END IF;

  IF p_lock THEN
    SELECT * INTO v_coupon FROM public.coupons WHERE code = v_code FOR UPDATE;
  ELSE
    SELECT * INTO v_coupon FROM public.coupons WHERE code = v_code;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('valid', false, 'error', 'invalid_coupon');
  END IF;

  v_error := public.coupon_gate_error(v_coupon, p_subtotal, p_phone);
  IF v_error IS NOT NULL THEN
    RETURN jsonb_build_object(
      'valid', false,
      'error', v_error,
      'min_subtotal', v_coupon.min_subtotal
    );
  END IF;

  v_discount := public.coupon_compute_amount(v_coupon, p_lines, p_subtotal);
  IF v_discount <= 0 THEN
    RETURN jsonb_build_object(
      'valid', false,
      'error', 'min_order',
      'min_subtotal', v_coupon.min_subtotal
    );
  END IF;

  RETURN jsonb_build_object(
    'valid', true,
    'coupon_id', v_coupon.id,
    'code', v_coupon.code,
    'discount_type', v_coupon.discount_type,
    'discount_value', v_coupon.discount_value,
    'discount_amount', v_discount,
    'is_stackable', v_coupon.is_stackable,
    'requires_code', v_coupon.requires_code
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.evaluate_order_discounts(
  p_code text,
  p_subtotal numeric,
  p_phone text,
  p_lock boolean,
  p_lines jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code text;
  v_coded public.coupons%ROWTYPE;
  v_coded_id uuid;
  v_coded_stackable boolean := false;
  v_auto public.coupons%ROWTYPE;
  v_error text;
  v_amount numeric;
  v_candidates jsonb := '[]'::jsonb;
  v_chosen jsonb := '[]'::jsonb;
  v_row record;
  v_non_stackable_applied boolean := false;
  v_remaining numeric;
  v_applied numeric;
  v_total numeric := 0;
  v_primary_id uuid;
  v_primary_code text;
  v_primary_type text;
  v_primary_value numeric;
BEGIN
  v_code := NULLIF(upper(btrim(COALESCE(p_code, ''))), '');
  v_remaining := round(GREATEST(p_subtotal, 0), 2);

  IF p_lock THEN
    PERFORM 1
    FROM public.coupons
    WHERE is_active IS TRUE
      AND requires_code IS FALSE
    FOR UPDATE;
  END IF;

  IF v_code IS NOT NULL THEN
    IF p_lock THEN
      SELECT * INTO v_coded FROM public.coupons WHERE code = v_code FOR UPDATE;
    ELSE
      SELECT * INTO v_coded FROM public.coupons WHERE code = v_code;
    END IF;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('valid', false, 'error', 'invalid_coupon');
    END IF;

    v_error := public.coupon_gate_error(v_coded, p_subtotal, p_phone);
    IF v_error IS NOT NULL THEN
      RETURN jsonb_build_object(
        'valid', false,
        'error', v_error,
        'min_subtotal', v_coded.min_subtotal
      );
    END IF;

    v_amount := public.coupon_compute_amount(v_coded, p_lines, p_subtotal);
    IF v_amount <= 0 THEN
      RETURN jsonb_build_object(
        'valid', false,
        'error', 'min_order',
        'min_subtotal', v_coded.min_subtotal
      );
    END IF;

    v_coded_id := v_coded.id;
    v_coded_stackable := v_coded.is_stackable IS TRUE;

    v_candidates := v_candidates || jsonb_build_array(
      jsonb_build_object(
        'coupon_id', v_coded.id,
        'code', v_coded.code,
        'discount_type', v_coded.discount_type,
        'discount_value', v_coded.discount_value,
        'discount_amount', v_amount,
        'is_stackable', v_coded.is_stackable,
        'automatic', v_coded.requires_code IS NOT TRUE,
        'requires_code', v_coded.requires_code IS TRUE
      )
    );
  END IF;

  FOR v_auto IN
    SELECT *
    FROM public.coupons
    WHERE is_active IS TRUE
      AND requires_code IS FALSE
      AND (v_coded_id IS NULL OR id <> v_coded_id)
  LOOP
    IF public.coupon_gate_error(v_auto, p_subtotal, p_phone) IS NOT NULL THEN
      CONTINUE;
    END IF;
    IF v_code IS NOT NULL AND v_coded_stackable AND v_auto.is_stackable IS NOT TRUE THEN
      CONTINUE;
    END IF;
    IF v_code IS NOT NULL AND v_coded_stackable IS NOT TRUE THEN
      CONTINUE;
    END IF;

    v_amount := public.coupon_compute_amount(v_auto, p_lines, p_subtotal);
    IF v_amount <= 0 THEN
      CONTINUE;
    END IF;

    v_candidates := v_candidates || jsonb_build_array(
      jsonb_build_object(
        'coupon_id', v_auto.id,
        'code', v_auto.code,
        'discount_type', v_auto.discount_type,
        'discount_value', v_auto.discount_value,
        'discount_amount', v_amount,
        'is_stackable', v_auto.is_stackable,
        'automatic', true,
        'requires_code', false
      )
    );
  END LOOP;

  FOR v_row IN
    SELECT *
    FROM jsonb_to_recordset(v_candidates) AS x(
      coupon_id uuid,
      code text,
      discount_type text,
      discount_value numeric,
      discount_amount numeric,
      is_stackable boolean,
      automatic boolean,
      requires_code boolean
    )
    ORDER BY CASE WHEN x.is_stackable THEN 1 ELSE 0 END,
             x.discount_amount DESC,
             x.coupon_id
  LOOP
    IF v_remaining <= 0 THEN
      EXIT;
    END IF;
    IF v_row.is_stackable IS NOT TRUE AND v_non_stackable_applied THEN
      CONTINUE;
    END IF;

    v_applied := round(LEAST(v_row.discount_amount, v_remaining), 2);
    IF v_applied <= 0 THEN
      CONTINUE;
    END IF;

    v_chosen := v_chosen || jsonb_build_array(
      jsonb_build_object(
        'coupon_id', v_row.coupon_id,
        'code', v_row.code,
        'discount_type', v_row.discount_type,
        'discount_value', v_row.discount_value,
        'discount_amount', v_applied,
        'is_stackable', v_row.is_stackable,
        'automatic', v_row.automatic,
        'requires_code', COALESCE(v_row.requires_code, v_row.automatic IS NOT TRUE)
      )
    );
    v_total := round(v_total + v_applied, 2);
    v_remaining := round(v_remaining - v_applied, 2);
    IF v_row.is_stackable IS NOT TRUE THEN
      v_non_stackable_applied := true;
    END IF;
  END LOOP;

  IF v_code IS NOT NULL THEN
    v_primary_id := v_coded.id;
    v_primary_code := v_coded.code;
    v_primary_type := v_coded.discount_type;
    v_primary_value := v_coded.discount_value;
  ELSIF jsonb_array_length(v_chosen) > 0 THEN
    v_primary_id := (v_chosen->0->>'coupon_id')::uuid;
    v_primary_code := v_chosen->0->>'code';
    v_primary_type := v_chosen->0->>'discount_type';
    v_primary_value := (v_chosen->0->>'discount_value')::numeric;
  END IF;

  RETURN jsonb_build_object(
    'valid', true,
    'error', NULL,
    'coupon_id', v_primary_id,
    'code', v_primary_code,
    'discount_type', v_primary_type,
    'discount_value', v_primary_value,
    'discount_amount', v_total,
    'applications', v_chosen
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.preview_customer_coupon(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_coupon_code text;
  v_customer_phone text;
  v_client_ip text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_phone_count integer;
  v_ip_count integer;
  v_item_count integer;
  v_resolved jsonb;
  v_lines jsonb := '[]'::jsonb;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object('valid', false, 'error', 'feature_disabled');
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    DELETE FROM public.coupon_preview_attempts
    WHERE created_at < now() - interval '1 hour';

    IF v_customer_phone IS NOT NULL THEN
      SELECT count(*) INTO v_phone_count
      FROM public.coupon_preview_attempts
      WHERE phone_key = v_customer_phone
        AND created_at > now() - interval '15 minutes';
      IF v_phone_count >= 20 THEN
        RAISE EXCEPTION 'rate_limited';
      END IF;
    END IF;

    IF v_client_ip IS NOT NULL THEN
      SELECT count(*) INTO v_ip_count
      FROM public.coupon_preview_attempts
      WHERE ip_key = v_client_ip
        AND created_at > now() - interval '15 minutes';
      IF v_ip_count >= 30 THEN
        RAISE EXCEPTION 'rate_limited';
      END IF;
    END IF;

    INSERT INTO public.coupon_preview_attempts (phone_key, ip_key)
    VALUES (v_customer_phone, v_client_ip);
  END IF;

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);
    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'quantity', v_qty,
        'unit_price', v_unit
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  v_resolved := public.evaluate_order_discounts(
    v_coupon_code, v_subtotal, v_customer_phone, false, v_lines
  );

  IF v_coupon_code IS NOT NULL
     AND COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object(
      'valid', false,
      'error', COALESCE(v_resolved->>'error', 'invalid_coupon'),
      'code', v_coupon_code,
      'discount_amount', 0,
      'subtotal', v_subtotal,
      'tax', 0,
      'service', 0,
      'total', v_subtotal,
      'applications', '[]'::jsonb
    );
  END IF;

  IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service, 2);

  RETURN jsonb_build_object(
    'valid', true,
    'error', NULL,
    'code', v_resolved->>'code',
    'discount_type', v_resolved->>'discount_type',
    'discount_value', (v_resolved->>'discount_value')::numeric,
    'discount_amount', v_discount,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'total', v_total,
    'applications', COALESCE(v_resolved->'applications', '[]'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_applications jsonb := '[]'::jsonb;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  IF COALESCE((v_restaurant->>'accepting_orders')::boolean, true) IS NOT TRUE THEN
    RAISE EXCEPTION 'orders_closed';
  END IF;

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_product.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_product.dining_price;
    ELSIF v_product.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_product.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_product.takeaway_price;
    ELSE
      v_unit := v_product.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar,
        'name_en', v_product.name_en,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF COALESCE((v_features->>'coupons')::boolean, false) IS TRUE THEN
    v_resolved := public.evaluate_order_discounts(
      v_coupon_code, v_subtotal, v_customer_phone, true, v_lines
    );
    IF v_coupon_code IS NOT NULL
       AND COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;
    IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
      v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
      v_coupon_id := NULLIF(v_resolved->>'coupon_id', '')::uuid;
      v_coupon_code := NULLIF(v_resolved->>'code', '');
      v_applications := COALESCE(v_resolved->'applications', '[]'::jsonb);
    END IF;
  ELSIF v_coupon_code IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_coupon';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF jsonb_typeof(v_applications) = 'array' AND jsonb_array_length(v_applications) > 0 THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    )
    SELECT
      (x->>'coupon_id')::uuid,
      v_order_id,
      x->>'code',
      (x->>'discount_amount')::numeric,
      v_customer_phone
    FROM jsonb_array_elements(v_applications) AS x;

    UPDATE public.coupons c
    SET redeemed_count = c.redeemed_count + 1
    FROM jsonb_array_elements(v_applications) AS x
    WHERE c.id = (x->>'coupon_id')::uuid;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.place_staff_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_coupon_code text;
  v_qty integer;
  v_size text;
  v_weight integer;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_applications jsonb := '[]'::jsonb;
  v_rec record;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_rec IN
    SELECT
      e.value AS item,
      p.id AS product_id,
      p.name_ar,
      p.name_en,
      p.name_fr,
      p.name_nl,
      p.dining_price,
      p.takeaway_price,
      p.has_size_options,
      p.price_per_kg,
      p.is_available
    FROM jsonb_array_elements(payload->'items') WITH ORDINALITY AS e(value, ordinality)
    LEFT JOIN public.order_products p
      ON p.id = CASE
        WHEN (e.value->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (e.value->>'product_id')::uuid
        ELSE NULL
      END
    ORDER BY e.ordinality
  LOOP
    v_qty := COALESCE((v_rec.item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_rec.item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    BEGIN
      v_weight := NULLIF((v_rec.item->>'weight_grams')::integer, 0);
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'invalid_payload';
    END;

    IF v_weight IS NOT NULL AND (v_weight < 1 OR v_weight > 10000) THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    IF v_rec.product_id IS NULL OR v_rec.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_rec.item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_weight IS NOT NULL AND v_rec.price_per_kg IS NOT NULL THEN
      v_unit := round(v_rec.price_per_kg * v_weight / 1000.0);
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_rec.dining_price;
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_rec.takeaway_price;
    ELSIF v_dining_mode = 'takeaway' THEN
      v_unit := v_rec.takeaway_price;
    ELSE
      v_unit := v_rec.dining_price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_rec.product_id,
        'name_ar', v_rec.name_ar,
        'name_en', v_rec.name_en,
        'name_fr', v_rec.name_fr,
        'name_nl', v_rec.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'weight_grams', v_weight,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF COALESCE((v_features->>'coupons')::boolean, false) IS TRUE THEN
    v_resolved := public.evaluate_order_discounts(
      v_coupon_code, v_subtotal, v_customer_phone, true, v_lines
    );
    IF v_coupon_code IS NOT NULL
       AND COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;
    IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
      v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
      v_coupon_id := NULLIF(v_resolved->>'coupon_id', '')::uuid;
      v_coupon_code := NULLIF(v_resolved->>'code', '');
      v_applications := COALESCE(v_resolved->'applications', '[]'::jsonb);
    END IF;
  ELSIF v_coupon_code IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_coupon';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, true, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, weight_grams, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.weight_grams,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    weight_grams integer,
    notes text
  );

  IF jsonb_typeof(v_applications) = 'array' AND jsonb_array_length(v_applications) > 0 THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    )
    SELECT
      (x->>'coupon_id')::uuid,
      v_order_id,
      x->>'code',
      (x->>'discount_amount')::numeric,
      v_customer_phone
    FROM jsonb_array_elements(v_applications) AS x;

    UPDATE public.coupons c
    SET redeemed_count = c.redeemed_count + 1
    FROM jsonb_array_elements(v_applications) AS x
    WHERE c.id = (x->>'coupon_id')::uuid;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

REVOKE ALL ON FUNCTION public.coupon_compute_amount(public.coupons, jsonb, numeric) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.coupon_gate_error(public.coupons, numeric, text) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.resolve_coupon_discount(text, numeric, text, boolean, jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.evaluate_order_discounts(text, numeric, text, boolean, jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.preview_customer_coupon(jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.place_customer_order(jsonb) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.place_staff_order(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.preview_customer_coupon(jsonb) TO anon, authenticated;

GRANT EXECUTE ON FUNCTION public.place_customer_order(jsonb) TO anon, authenticated;

GRANT EXECUTE ON FUNCTION public.place_staff_order(jsonb) TO authenticated;


-- ===== from warda-shamya 036_product_weight_pricing.sql =====


-- ===== from warda-shamya 037_daily_ops_payment_void.sql =====

-- Daily ops: register payment close, void lines/orders, shift guard
-- Version: 037
-- Date: 2026-09-23
-- Ala Keefak + Hettsamaka daily ops (staff RPCs only for payment/void)

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS payment_method VARCHAR(20),
  ADD COLUMN IF NOT EXISTS amount_received NUMERIC(10, 2),
  ADD COLUMN IF NOT EXISTS change_due NUMERIC(10, 2),
  ADD COLUMN IF NOT EXISTS paid_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS void_reason TEXT,
  ADD COLUMN IF NOT EXISTS order_channel VARCHAR(20) NOT NULL DEFAULT 'online';

ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_payment_method_check;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_payment_method_check CHECK (
    payment_method IS NULL OR payment_method IN ('cash', 'card', 'instapay')
  );

ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_order_channel_check;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_order_channel_check CHECK (
    order_channel IN ('online', 'cashier')
  );

ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS voided_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS void_reason TEXT;

CREATE INDEX IF NOT EXISTS idx_orders_table_open_dine_in
  ON public.orders (table_number, created_at DESC)
  WHERE dining_mode = 'dining'
    AND status NOT IN ('completed', 'cancelled')
    AND table_number IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_orders_paid_at
  ON public.orders (paid_at DESC)
  WHERE paid_at IS NOT NULL;

CREATE OR REPLACE FUNCTION public.assert_order_not_in_closed_shift(p_order_created_at timestamptz)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.shift_closes sc
    WHERE p_order_created_at >= sc.period_start
      AND p_order_created_at <= sc.period_end
  ) THEN
    RAISE EXCEPTION 'shift_closed';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_bypass boolean := current_setting('warda.order_rpc_bypass', true) = '1';
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  NEW.table_number := OLD.table_number;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.delivery_location_id := OLD.delivery_location_id;
  NEW.notes := OLD.notes;
  NEW.subtotal := OLD.subtotal;
  NEW.tax := OLD.tax;
  NEW.service := OLD.service;
  NEW.discount_amount := OLD.discount_amount;
  NEW.coupon_id := OLD.coupon_id;
  NEW.coupon_code := OLD.coupon_code;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;

  IF v_bypass THEN
    IF NEW.payment_method IS NOT NULL THEN
      NEW.payment_method := lower(btrim(NEW.payment_method));
    END IF;
    IF NEW.amount_received IS NOT NULL THEN
      NEW.amount_received := round(greatest(COALESCE(NEW.amount_received, 0), 0), 2);
    END IF;
    IF NEW.change_due IS NOT NULL THEN
      NEW.change_due := round(greatest(COALESCE(NEW.change_due, 0), 0), 2);
    END IF;
  ELSE
    NEW.payment_method := OLD.payment_method;
    NEW.amount_received := OLD.amount_received;
    NEW.change_due := OLD.change_due;
    NEW.paid_at := OLD.paid_at;
    NEW.void_reason := OLD.void_reason;
  END IF;

  NEW.order_channel := OLD.order_channel;

  IF NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee THEN
    NEW.delivery_fee := round(greatest(least(COALESCE(NEW.delivery_fee, 0), 99999.99), 0), 2);
    NEW.total := round(
      OLD.subtotal - OLD.discount_amount + OLD.tax + OLD.service + NEW.delivery_fee,
      2
    );
  ELSE
    NEW.delivery_fee := OLD.delivery_fee;
    IF NOT v_bypass OR NEW.total IS NOT DISTINCT FROM OLD.total THEN
      NEW.total := OLD.total;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.close_order_payment(
  p_order_id uuid,
  p_payment_method text,
  p_amount_received numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_method text;
  v_received numeric;
  v_change numeric;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_method := lower(btrim(COALESCE(p_payment_method, '')));
  IF v_method NOT IN ('cash', 'card', 'instapay') THEN
    RAISE EXCEPTION 'invalid_payment_method';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_order.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_paid';
  END IF;

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'order_cancelled';
  END IF;

  IF v_method = 'cash' THEN
    IF p_amount_received IS NULL OR NOT (p_amount_received >= v_order.total) THEN
      RAISE EXCEPTION 'insufficient_cash';
    END IF;
    v_received := round(p_amount_received, 2);
    v_change := round(v_received - v_order.total, 2);
  ELSE
    v_received := v_order.total;
    v_change := 0;
  END IF;

  PERFORM set_config('warda.order_rpc_bypass', '1', true);

  UPDATE public.orders
  SET
    payment_method = v_method,
    amount_received = v_received,
    change_due = v_change,
    paid_at = now(),
    updated_at = now()
  WHERE id = p_order_id;

  RETURN jsonb_build_object(
    'id', p_order_id,
    'payment_method', v_method,
    'amount_received', v_received,
    'change_due', v_change,
    'paid_at', now(),
    'status', v_order.status,
    'total', v_order.total
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.void_order_item(
  p_item_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_item public.order_items%ROWTYPE;
  v_reason text;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_reason := btrim(COALESCE(p_reason, ''));
  IF v_reason = '' OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'reason_required';
  END IF;

  SELECT oi.* INTO v_item
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE oi.id = p_item_id
  FOR UPDATE OF oi;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'item_not_found';
  END IF;

  IF v_item.voided_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_voided';
  END IF;

  PERFORM public.assert_order_not_in_closed_shift(
    (SELECT created_at FROM public.orders WHERE id = v_item.order_id)
  );

  UPDATE public.order_items
  SET voided_at = now(), void_reason = v_reason
  WHERE id = p_item_id;

  RETURN jsonb_build_object('id', p_item_id, 'voided_at', now(), 'void_reason', v_reason);
END;
$$;

CREATE OR REPLACE FUNCTION public.void_order(
  p_order_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_reason text;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_reason := btrim(COALESCE(p_reason, ''));
  IF v_reason = '' OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'reason_required';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'already_voided';
  END IF;

  PERFORM public.assert_order_not_in_closed_shift(v_order.created_at);

  PERFORM set_config('warda.order_rpc_bypass', '1', true);

  UPDATE public.orders
  SET status = 'cancelled', void_reason = v_reason, updated_at = now()
  WHERE id = p_order_id;

  RETURN jsonb_build_object(
    'id', p_order_id,
    'status', 'cancelled',
    'void_reason', v_reason
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.stamp_order_channel()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NOT NULL THEN
    NEW.order_channel := 'cashier';
  ELSIF NEW.order_channel IS NULL OR btrim(NEW.order_channel) = '' THEN
    NEW.order_channel := 'online';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS orders_stamp_channel ON public.orders;

CREATE TRIGGER orders_stamp_channel
  BEFORE INSERT ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.stamp_order_channel();

REVOKE ALL ON FUNCTION public.assert_order_not_in_closed_shift(timestamptz) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.stamp_order_channel() FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.close_order_payment(uuid, text, numeric) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.void_order_item(uuid, text) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.void_order(uuid, text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.close_order_payment(uuid, text, numeric) TO authenticated;

GRANT EXECUTE ON FUNCTION public.void_order_item(uuid, text) TO authenticated;

GRANT EXECUTE ON FUNCTION public.void_order(uuid, text) TO authenticated;

COMMENT ON COLUMN public.orders.payment_method IS 'Register close: cash, card, or instapay (staff RPC only).';

COMMENT ON COLUMN public.orders.void_reason IS 'Staff void reason when order status is cancelled.';

COMMENT ON COLUMN public.order_items.voided_at IS 'When a line was voided at register; row kept for audit.';


-- ===== from warda-shamya 038_daily_ops_order_edit.sql =====

-- Daily ops phase 2: edit open orders, recalculate totals after void/edit
-- Version: 038
-- Date: 2026-09-23
-- Staff RPCs: update qty, append items, recalculate totals

CREATE OR REPLACE FUNCTION public.recalculate_order_totals(p_order_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_subtotal numeric := 0;
  v_discount numeric;
  v_taxable numeric;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric;
  v_restaurant jsonb;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  SELECT COALESCE(sum(oi.quantity * oi.unit_price), 0)
  INTO v_subtotal
  FROM public.order_items oi
  WHERE oi.order_id = p_order_id
    AND oi.voided_at IS NULL;

  v_subtotal := round(v_subtotal, 2);
  v_discount := round(least(COALESCE(v_order.discount_amount, 0), v_subtotal), 2);

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';
  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + COALESCE(v_order.delivery_fee, 0), 2);

  PERFORM set_config('warda.order_rpc_bypass', '1', true);

  UPDATE public.orders
  SET
    subtotal = v_subtotal,
    discount_amount = v_discount,
    tax = v_tax,
    service = v_service,
    total = v_total,
    updated_at = now()
  WHERE id = p_order_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.assert_order_editable(p_order_id uuid)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_order.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_paid';
  END IF;

  IF v_order.status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'order_closed';
  END IF;

  PERFORM public.assert_order_not_in_closed_shift(v_order.created_at);

  RETURN v_order;
END;
$$;

CREATE OR REPLACE FUNCTION public.void_order_item(
  p_item_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_item public.order_items%ROWTYPE;
  v_reason text;
  v_order_id uuid;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_reason := btrim(COALESCE(p_reason, ''));
  IF v_reason = '' OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'reason_required';
  END IF;

  SELECT oi.* INTO v_item
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE oi.id = p_item_id
  FOR UPDATE OF oi;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'item_not_found';
  END IF;

  IF v_item.voided_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_voided';
  END IF;

  v_order_id := v_item.order_id;
  PERFORM public.assert_order_editable(v_order_id);

  UPDATE public.order_items
  SET voided_at = now(), void_reason = v_reason
  WHERE id = p_item_id;

  PERFORM public.recalculate_order_totals(v_order_id);

  RETURN jsonb_build_object('id', p_item_id, 'voided_at', now(), 'void_reason', v_reason);
END;
$$;

CREATE OR REPLACE FUNCTION public.update_order_item_quantity(
  p_item_id uuid,
  p_quantity integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_item public.order_items%ROWTYPE;
  v_order_id uuid;
BEGIN
  IF p_quantity IS NULL OR p_quantity < 1 OR p_quantity > 99 THEN
    RAISE EXCEPTION 'invalid_quantity';
  END IF;

  SELECT oi.* INTO v_item
  FROM public.order_items oi
  WHERE oi.id = p_item_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'item_not_found';
  END IF;

  IF v_item.voided_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_voided';
  END IF;

  v_order_id := v_item.order_id;
  PERFORM public.assert_order_editable(v_order_id);

  UPDATE public.order_items
  SET quantity = p_quantity
  WHERE id = p_item_id;

  PERFORM public.recalculate_order_totals(v_order_id);

  RETURN jsonb_build_object('id', p_item_id, 'quantity', p_quantity);
END;
$$;

CREATE OR REPLACE FUNCTION public.append_items_to_order(
  p_order_id uuid,
  p_items jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_max_notes integer;
  v_qty integer;
  v_size text;
  v_weight integer;
  v_unit numeric;
  v_item_notes text;
  v_rec record;
  v_added integer := 0;
  v_restaurant jsonb;
BEGIN
  v_order := public.assert_order_editable(p_order_id);

  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  IF jsonb_array_length(p_items) IS NULL OR jsonb_array_length(p_items) < 1 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  IF (
    SELECT count(*)
    FROM public.order_items
    WHERE order_id = p_order_id
  ) + jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION 'too_many_items';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';
  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);

  FOR v_rec IN
    SELECT
      e.value AS item,
      p.id AS product_id,
      p.name_ar,
      p.name_en,
      p.name_fr,
      p.name_nl,
      p.dining_price,
      p.takeaway_price,
      p.has_size_options,
      p.price_per_kg,
      p.is_available
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(value, ordinality)
    LEFT JOIN public.order_products p
      ON p.id = CASE
        WHEN (e.value->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (e.value->>'product_id')::uuid
        ELSE NULL
      END
    ORDER BY e.ordinality
  LOOP
    v_qty := COALESCE((v_rec.item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_rec.item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'large') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    BEGIN
      v_weight := NULLIF((v_rec.item->>'weight_grams')::integer, 0);
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'invalid_payload';
    END;

    IF v_weight IS NOT NULL AND (v_weight < 1 OR v_weight > 10000) THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    IF v_rec.product_id IS NULL OR v_rec.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_rec.item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_weight IS NOT NULL AND v_rec.price_per_kg IS NOT NULL THEN
      v_unit := round(v_rec.price_per_kg * v_weight / 1000.0);
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'small' THEN
      v_unit := v_rec.dining_price;
    ELSIF v_rec.has_size_options IS TRUE AND v_size = 'large' THEN
      v_unit := v_rec.takeaway_price;
    ELSIF v_order.dining_mode = 'takeaway' THEN
      v_unit := v_rec.takeaway_price;
    ELSE
      v_unit := v_rec.dining_price;
    END IF;

    INSERT INTO public.order_items (
      order_id, product_id, name_ar, name_en, name_fr, name_nl,
      quantity, unit_price, size_option, weight_grams, notes
    ) VALUES (
      p_order_id,
      v_rec.product_id,
      v_rec.name_ar,
      v_rec.name_en,
      v_rec.name_fr,
      v_rec.name_nl,
      v_qty,
      v_unit,
      v_size,
      v_weight,
      v_item_notes
    );

    v_added := v_added + 1;
  END LOOP;

  PERFORM public.recalculate_order_totals(p_order_id);

  RETURN jsonb_build_object('order_id', p_order_id, 'added', v_added);
END;
$$;

REVOKE ALL ON FUNCTION public.recalculate_order_totals(uuid) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.assert_order_editable(uuid) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.update_order_item_quantity(uuid, integer) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.append_items_to_order(uuid, jsonb) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.update_order_item_quantity(uuid, integer) TO authenticated;

GRANT EXECUTE ON FUNCTION public.append_items_to_order(uuid, jsonb) TO authenticated;

COMMENT ON FUNCTION public.recalculate_order_totals(uuid) IS 'Recompute subtotal/tax/service/total from non-voided lines (staff RPC internal).';

COMMENT ON FUNCTION public.update_order_item_quantity(uuid, integer) IS 'Staff: change qty on an open unpaid order; recalculates totals.';

COMMENT ON FUNCTION public.append_items_to_order(uuid, jsonb) IS 'Staff: add lines to an open unpaid order; recalculates totals.';


-- ===== from warda-shamya 039_daily_ops_coupon_recalc.sql =====

-- Daily ops phase 3: coupon re-evaluation on edit, allow RPC total recalc through trigger
-- Version: 039
-- Date: 2026-09-23

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_bypass boolean := current_setting('warda.order_rpc_bypass', true) = '1';
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  NEW.table_number := OLD.table_number;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.delivery_location_id := OLD.delivery_location_id;
  NEW.notes := OLD.notes;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;
  NEW.order_channel := OLD.order_channel;

  IF NOT v_bypass THEN
    NEW.subtotal := OLD.subtotal;
    NEW.tax := OLD.tax;
    NEW.service := OLD.service;
    NEW.discount_amount := OLD.discount_amount;
    NEW.coupon_id := OLD.coupon_id;
    NEW.coupon_code := OLD.coupon_code;
    NEW.payment_method := OLD.payment_method;
    NEW.amount_received := OLD.amount_received;
    NEW.change_due := OLD.change_due;
    NEW.paid_at := OLD.paid_at;
    NEW.void_reason := OLD.void_reason;
  ELSE
    IF NEW.payment_method IS NOT NULL THEN
      NEW.payment_method := lower(btrim(NEW.payment_method));
    END IF;
    IF NEW.amount_received IS NOT NULL THEN
      NEW.amount_received := round(greatest(COALESCE(NEW.amount_received, 0), 0), 2);
    END IF;
    IF NEW.change_due IS NOT NULL THEN
      NEW.change_due := round(greatest(COALESCE(NEW.change_due, 0), 0), 2);
    END IF;
  END IF;

  IF NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee THEN
    NEW.delivery_fee := round(greatest(least(COALESCE(NEW.delivery_fee, 0), 99999.99), 0), 2);
    IF NOT v_bypass THEN
      NEW.total := round(
        OLD.subtotal - OLD.discount_amount + OLD.tax + OLD.service + NEW.delivery_fee,
        2
      );
    END IF;
  ELSIF NOT v_bypass THEN
    NEW.delivery_fee := OLD.delivery_fee;
    NEW.total := OLD.total;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.recalculate_order_totals(p_order_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_taxable numeric;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric;
  v_restaurant jsonb;
  v_features jsonb;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_lines jsonb := '[]'::jsonb;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_coupon_code text;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'product_id', oi.product_id,
        'quantity', oi.quantity,
        'unit_price', oi.unit_price
      )
      ORDER BY oi.created_at
    ),
    '[]'::jsonb
  )
  INTO v_lines
  FROM public.order_items oi
  WHERE oi.order_id = p_order_id
    AND oi.voided_at IS NULL;

  SELECT COALESCE(sum(oi.quantity * oi.unit_price), 0)
  INTO v_subtotal
  FROM public.order_items oi
  WHERE oi.order_id = p_order_id
    AND oi.voided_at IS NULL;

  v_subtotal := round(v_subtotal, 2);

  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';
  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);

  v_coupon_id := v_order.coupon_id;
  v_coupon_code := v_order.coupon_code;

  IF COALESCE((v_features->>'coupons')::boolean, false) IS TRUE THEN
    v_resolved := public.evaluate_order_discounts(
      v_order.coupon_code,
      v_subtotal,
      v_order.customer_phone,
      false,
      v_lines
    );

    IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
      v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
      v_coupon_id := NULLIF(v_resolved->>'coupon_id', '')::uuid;
      v_coupon_code := NULLIF(v_resolved->>'code', '');
    ELSE
      v_discount := 0;
      v_coupon_id := NULL;
      v_coupon_code := NULL;
    END IF;
  ELSE
    v_discount := round(least(COALESCE(v_order.discount_amount, 0), v_subtotal), 2);
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + COALESCE(v_order.delivery_fee, 0), 2);

  PERFORM set_config('warda.order_rpc_bypass', '1', true);

  UPDATE public.orders
  SET
    subtotal = v_subtotal,
    discount_amount = v_discount,
    coupon_id = v_coupon_id,
    coupon_code = v_coupon_code,
    tax = v_tax,
    service = v_service,
    total = v_total,
    updated_at = now()
  WHERE id = p_order_id;
END;
$$;

COMMENT ON FUNCTION public.recalculate_order_totals(uuid) IS
  'Recompute subtotal/discount/tax/service/total from non-voided lines; re-evaluates coupons when enabled.';


-- ===== from warda-shamya 040_daily_ops_refund_transfer.sql =====

-- Daily ops phase 4: paid-order refunds, dine-in table transfer, void guard
-- Version: 040
-- Date: 2026-09-23

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS refunded_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS refund_reason TEXT;

CREATE INDEX IF NOT EXISTS idx_orders_refunded_at
  ON public.orders (refunded_at DESC)
  WHERE refunded_at IS NOT NULL;

CREATE OR REPLACE FUNCTION public.protect_order_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_bypass boolean := current_setting('warda.order_rpc_bypass', true) = '1';
  v_table_transfer boolean := current_setting('warda.order_table_transfer', true) = '1';
BEGIN
  NEW.id := OLD.id;
  NEW.order_number := OLD.order_number;
  NEW.dining_mode := OLD.dining_mode;
  NEW.fulfillment_type := OLD.fulfillment_type;
  IF NOT v_table_transfer THEN
    NEW.table_number := OLD.table_number;
  END IF;
  NEW.customer_name := OLD.customer_name;
  NEW.customer_phone := OLD.customer_phone;
  NEW.delivery_address := OLD.delivery_address;
  NEW.delivery_location_id := OLD.delivery_location_id;
  NEW.notes := OLD.notes;
  NEW.currency := OLD.currency;
  NEW.locale := OLD.locale;
  NEW.created_at := OLD.created_at;
  NEW.order_channel := OLD.order_channel;

  IF NOT v_bypass THEN
    NEW.subtotal := OLD.subtotal;
    NEW.tax := OLD.tax;
    NEW.service := OLD.service;
    NEW.discount_amount := OLD.discount_amount;
    NEW.coupon_id := OLD.coupon_id;
    NEW.coupon_code := OLD.coupon_code;
    NEW.payment_method := OLD.payment_method;
    NEW.amount_received := OLD.amount_received;
    NEW.change_due := OLD.change_due;
    NEW.paid_at := OLD.paid_at;
    NEW.void_reason := OLD.void_reason;
    NEW.refunded_at := OLD.refunded_at;
    NEW.refund_reason := OLD.refund_reason;
  ELSE
    IF NEW.payment_method IS NOT NULL THEN
      NEW.payment_method := lower(btrim(NEW.payment_method));
    END IF;
    IF NEW.amount_received IS NOT NULL THEN
      NEW.amount_received := round(greatest(COALESCE(NEW.amount_received, 0), 0), 2);
    END IF;
    IF NEW.change_due IS NOT NULL THEN
      NEW.change_due := round(greatest(COALESCE(NEW.change_due, 0), 0), 2);
    END IF;
  END IF;

  IF NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee THEN
    NEW.delivery_fee := round(greatest(least(COALESCE(NEW.delivery_fee, 0), 99999.99), 0), 2);
    IF NOT v_bypass THEN
      NEW.total := round(
        OLD.subtotal - OLD.discount_amount + OLD.tax + OLD.service + NEW.delivery_fee,
        2
      );
    END IF;
  ELSIF NOT v_bypass THEN
    NEW.delivery_fee := OLD.delivery_fee;
    NEW.total := OLD.total;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.refund_order_payment(
  p_order_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_reason text;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_reason := btrim(COALESCE(p_reason, ''));
  IF v_reason = '' OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'reason_required';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_order.paid_at IS NULL THEN
    RAISE EXCEPTION 'not_paid';
  END IF;

  IF v_order.refunded_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_refunded';
  END IF;

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'already_refunded';
  END IF;

  PERFORM public.assert_order_not_in_closed_shift(v_order.created_at);

  PERFORM set_config('warda.order_rpc_bypass', '1', true);

  UPDATE public.orders
  SET
    refunded_at = now(),
    refund_reason = v_reason,
    status = 'cancelled',
    updated_at = now()
  WHERE id = p_order_id
  RETURNING * INTO v_order;

  RETURN to_jsonb(v_order);
END;
$$;

CREATE OR REPLACE FUNCTION public.transfer_order_table(
  p_order_id uuid,
  p_table_number text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_table text;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_table := btrim(COALESCE(p_table_number, ''));
  IF v_table = '' OR char_length(v_table) > 20 THEN
    RAISE EXCEPTION 'invalid_table';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_order.dining_mode <> 'dining' THEN
    RAISE EXCEPTION 'not_dine_in';
  END IF;

  IF v_order.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_paid';
  END IF;

  IF v_order.status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'order_closed';
  END IF;

  PERFORM public.assert_order_not_in_closed_shift(v_order.created_at);

  IF EXISTS (
    SELECT 1
    FROM public.orders o
    WHERE o.dining_mode = 'dining'
      AND o.table_number = v_table
      AND o.status NOT IN ('completed', 'cancelled')
      AND o.id <> p_order_id
  ) THEN
    RAISE EXCEPTION 'table_occupied';
  END IF;

  PERFORM set_config('warda.order_table_transfer', '1', true);

  UPDATE public.orders
  SET table_number = v_table, updated_at = now()
  WHERE id = p_order_id
  RETURNING * INTO v_order;

  PERFORM set_config('warda.order_table_transfer', '0', true);

  RETURN to_jsonb(v_order);
END;
$$;

CREATE OR REPLACE FUNCTION public.void_order(
  p_order_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_reason text;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  v_reason := btrim(COALESCE(p_reason, ''));
  IF v_reason = '' OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'reason_required';
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_order.paid_at IS NOT NULL THEN
    RAISE EXCEPTION 'already_paid';
  END IF;

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'already_voided';
  END IF;

  PERFORM public.assert_order_not_in_closed_shift(v_order.created_at);

  PERFORM set_config('warda.order_rpc_bypass', '1', true);

  UPDATE public.orders
  SET status = 'cancelled', void_reason = v_reason, updated_at = now()
  WHERE id = p_order_id;

  RETURN jsonb_build_object(
    'id', p_order_id,
    'status', 'cancelled',
    'void_reason', v_reason
  );
END;
$$;

REVOKE ALL ON FUNCTION public.refund_order_payment(uuid, text) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.transfer_order_table(uuid, text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.refund_order_payment(uuid, text) TO authenticated;

GRANT EXECUTE ON FUNCTION public.transfer_order_table(uuid, text) TO authenticated;

COMMENT ON COLUMN public.orders.refunded_at IS 'When a paid order was fully refunded at register.';

COMMENT ON COLUMN public.orders.refund_reason IS 'Staff reason for full refund; payment audit columns retained.';

COMMENT ON FUNCTION public.refund_order_payment(uuid, text) IS
  'Full refund for paid orders; keeps payment_method/amount_received/paid_at for audit.';

COMMENT ON FUNCTION public.transfer_order_table(uuid, text) IS
  'Move an open unpaid dine-in order to a free table.';


-- ===== from warda-shamya 041_product_extended_sizes.sql =====

ALTER TABLE public.order_items DROP CONSTRAINT IF EXISTS order_items_size_option_check;

ALTER TABLE public.order_items ADD CONSTRAINT order_items_size_option_check
  CHECK (size_option IS NULL OR size_option IN ('small', 'medium', 'large', 'family'));

CREATE OR REPLACE FUNCTION public.resolve_product_size_unit_price(
  p_has_size_options boolean,
  p_size text,
  p_dining_mode text,
  p_dining_price numeric,
  p_takeaway_price numeric,
  p_price_medium numeric DEFAULT NULL,
  p_price_family numeric DEFAULT NULL,
  p_size_small_enabled boolean DEFAULT true,
  p_size_medium_enabled boolean DEFAULT false,
  p_size_large_enabled boolean DEFAULT true,
  p_size_family_enabled boolean DEFAULT false
)
RETURNS numeric
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
  IF p_has_size_options IS TRUE AND p_size IS NOT NULL THEN
    CASE p_size
      WHEN 'small' THEN
        IF COALESCE(p_size_small_enabled, true) IS NOT TRUE THEN
          RAISE EXCEPTION 'size_disabled';
        END IF;
        RETURN p_dining_price;
      WHEN 'medium' THEN
        IF COALESCE(p_size_medium_enabled, false) IS NOT TRUE THEN
          RAISE EXCEPTION 'size_disabled';
        END IF;
        IF p_price_medium IS NULL THEN
          RAISE EXCEPTION 'invalid_payload';
        END IF;
        RETURN p_price_medium;
      WHEN 'large' THEN
        IF COALESCE(p_size_large_enabled, true) IS NOT TRUE THEN
          RAISE EXCEPTION 'size_disabled';
        END IF;
        RETURN p_takeaway_price;
      WHEN 'family' THEN
        IF COALESCE(p_size_family_enabled, false) IS NOT TRUE THEN
          RAISE EXCEPTION 'size_disabled';
        END IF;
        IF p_price_family IS NULL THEN
          RAISE EXCEPTION 'invalid_payload';
        END IF;
        RETURN p_price_family;
      ELSE
        RAISE EXCEPTION 'invalid_payload';
    END CASE;
  END IF;

  IF p_dining_mode = 'takeaway' THEN
    RETURN p_takeaway_price;
  END IF;
  RETURN p_dining_price;
END;
$$;

CREATE OR REPLACE FUNCTION public.preview_customer_coupon(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_coupon_code text;
  v_customer_phone text;
  v_client_ip text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_size_code text;
  v_size_row public.product_sizes%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_phone_count integer;
  v_ip_count integer;
  v_item_count integer;
  v_resolved jsonb;
  v_lines jsonb := '[]'::jsonb;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'coupons')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object('valid', false, 'error', 'feature_disabled');
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  IF v_coupon_code IS NOT NULL THEN
    DELETE FROM public.coupon_preview_attempts
    WHERE created_at < now() - interval '1 hour';

    IF v_customer_phone IS NOT NULL THEN
      SELECT count(*) INTO v_phone_count
      FROM public.coupon_preview_attempts
      WHERE phone_key = v_customer_phone
        AND created_at > now() - interval '15 minutes';
      IF v_phone_count >= 20 THEN
        RAISE EXCEPTION 'rate_limited';
      END IF;
    END IF;

    IF v_client_ip IS NOT NULL THEN
      SELECT count(*) INTO v_ip_count
      FROM public.coupon_preview_attempts
      WHERE ip_key = v_client_ip
        AND created_at > now() - interval '15 minutes';
      IF v_ip_count >= 30 THEN
        RAISE EXCEPTION 'rate_limited';
      END IF;
    END IF;

    INSERT INTO public.coupon_preview_attempts (phone_key, ip_key)
    VALUES (v_customer_phone, v_client_ip);
  END IF;

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'medium', 'large', 'family') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_unit := public.resolve_product_size_unit_price(
      v_product.has_size_options,
      v_size,
      v_dining_mode,
      v_product.dining_price,
      v_product.takeaway_price,
      v_product.price_medium,
      v_product.price_family,
      v_product.size_small_enabled,
      v_product.size_medium_enabled,
      v_product.size_large_enabled,
      v_product.size_family_enabled
    );

    v_size_code := NULLIF(btrim(COALESCE(v_item->>'size_code', '')), '');
    IF v_size_code IS NOT NULL THEN
      SELECT * INTO v_size_row
      FROM public.product_sizes
      WHERE product_id = v_product.id AND code = v_size_code;
      IF NOT FOUND OR v_size_row.is_enabled IS NOT TRUE OR v_size_row.is_sold_out IS TRUE THEN
        RAISE EXCEPTION 'product_unavailable';
      END IF;
      v_unit := v_size_row.price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);
    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'quantity', v_qty,
        'unit_price', v_unit
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  v_resolved := public.evaluate_order_discounts(
    v_coupon_code, v_subtotal, v_customer_phone, false, v_lines
  );

  IF v_coupon_code IS NOT NULL
     AND COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object(
      'valid', false,
      'error', COALESCE(v_resolved->>'error', 'invalid_coupon'),
      'code', v_coupon_code,
      'discount_amount', 0,
      'subtotal', v_subtotal,
      'tax', 0,
      'service', 0,
      'total', v_subtotal,
      'applications', '[]'::jsonb
    );
  END IF;

  IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
    v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service, 2);

  RETURN jsonb_build_object(
    'valid', true,
    'error', NULL,
    'code', v_resolved->>'code',
    'discount_type', v_resolved->>'discount_type',
    'discount_value', (v_resolved->>'discount_value')::numeric,
    'discount_amount', v_discount,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'total', v_total,
    'applications', COALESCE(v_resolved->'applications', '[]'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.place_customer_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_whatsapp_sent boolean;
  v_client_ip text;
  v_coupon_code text;
  v_item jsonb;
  v_product public.order_products%ROWTYPE;
  v_size_code text;
  v_size_row public.product_sizes%ROWTYPE;
  v_qty integer;
  v_size text;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_phone_count integer;
  v_ip_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_applications jsonb := '[]'::jsonb;
BEGIN
  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  IF COALESCE((v_restaurant->>'accepting_orders')::boolean, true) IS NOT TRUE THEN
    RAISE EXCEPTION 'orders_closed';
  END IF;

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_whatsapp_sent := COALESCE((payload->>'whatsapp_sent')::boolean, false);
  v_client_ip := NULLIF(btrim(COALESCE(payload->>'client_ip', '')), '');
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  DELETE FROM public.order_place_attempts
  WHERE created_at < now() - interval '1 hour';

  IF v_customer_phone IS NOT NULL THEN
    SELECT count(*) INTO v_phone_count
    FROM public.order_place_attempts
    WHERE phone_key = v_customer_phone
      AND created_at > now() - interval '15 minutes';
    IF v_phone_count >= 8 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  IF v_client_ip IS NOT NULL THEN
    SELECT count(*) INTO v_ip_count
    FROM public.order_place_attempts
    WHERE ip_key = v_client_ip
      AND created_at > now() - interval '15 minutes';
    IF v_ip_count >= 12 THEN
      RAISE EXCEPTION 'rate_limited';
    END IF;
  END IF;

  INSERT INTO public.order_place_attempts (phone_key, ip_key)
  VALUES (v_customer_phone, v_client_ip);

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_item IN SELECT value FROM jsonb_array_elements(payload->'items')
  LOOP
    v_qty := COALESCE((v_item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'medium', 'large', 'family') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    SELECT * INTO v_product
    FROM public.order_products
    WHERE id = (v_item->>'product_id')::uuid;

    IF NOT FOUND OR v_product.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    v_unit := public.resolve_product_size_unit_price(
      v_product.has_size_options,
      v_size,
      v_dining_mode,
      v_product.dining_price,
      v_product.takeaway_price,
      v_product.price_medium,
      v_product.price_family,
      v_product.size_small_enabled,
      v_product.size_medium_enabled,
      v_product.size_large_enabled,
      v_product.size_family_enabled
    );

    v_size_code := NULLIF(btrim(COALESCE(v_item->>'size_code', '')), '');
    IF v_size_code IS NOT NULL THEN
      SELECT * INTO v_size_row
      FROM public.product_sizes
      WHERE product_id = v_product.id AND code = v_size_code;
      IF NOT FOUND OR v_size_row.is_enabled IS NOT TRUE OR v_size_row.is_sold_out IS TRUE THEN
        RAISE EXCEPTION 'product_unavailable';
      END IF;
      v_unit := v_size_row.price;
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_product.id,
        'name_ar', v_product.name_ar || CASE WHEN v_size_code IS NOT NULL THEN ' (' || v_size_row.label_ar || ')' ELSE '' END,
        'name_en', v_product.name_en || CASE WHEN v_size_code IS NOT NULL THEN ' (' || v_size_row.label_en || ')' ELSE '' END,
        'name_fr', v_product.name_fr,
        'name_nl', v_product.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF COALESCE((v_features->>'coupons')::boolean, false) IS TRUE THEN
    v_resolved := public.evaluate_order_discounts(
      v_coupon_code, v_subtotal, v_customer_phone, true, v_lines
    );
    IF v_coupon_code IS NOT NULL
       AND COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;
    IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
      v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
      v_coupon_id := NULLIF(v_resolved->>'coupon_id', '')::uuid;
      v_coupon_code := NULLIF(v_resolved->>'code', '');
      v_applications := COALESCE(v_resolved->'applications', '[]'::jsonb);
    END IF;
  ELSIF v_coupon_code IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_coupon';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, v_whatsapp_sent, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    notes text
  );

  IF jsonb_typeof(v_applications) = 'array' AND jsonb_array_length(v_applications) > 0 THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    )
    SELECT
      (x->>'coupon_id')::uuid,
      v_order_id,
      x->>'code',
      (x->>'discount_amount')::numeric,
      v_customer_phone
    FROM jsonb_array_elements(v_applications) AS x;

    UPDATE public.coupons c
    SET redeemed_count = c.redeemed_count + 1
    FROM jsonb_array_elements(v_applications) AS x
    WHERE c.id = (x->>'coupon_id')::uuid;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.place_staff_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_features jsonb;
  v_restaurant jsonb;
  v_dining_mode text;
  v_fulfillment text;
  v_table_number text;
  v_customer_name text;
  v_customer_phone text;
  v_delivery_address text;
  v_delivery_address_details text;
  v_delivery_location_id uuid;
  v_delivery_fee numeric := 0;
  v_location public.delivery_locations%ROWTYPE;
  v_location_name text;
  v_notes text;
  v_locale text;
  v_coupon_code text;
  v_qty integer;
  v_size text;
  v_weight integer;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_tax numeric := 0;
  v_service numeric := 0;
  v_total numeric := 0;
  v_taxable numeric := 0;
  v_tax_rate numeric;
  v_service_rate numeric;
  v_apply_tax boolean;
  v_apply_service boolean;
  v_min_order numeric;
  v_max_notes integer;
  v_item_count integer;
  v_currency text;
  v_prefix text;
  v_order_id uuid;
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item_notes text;
  v_resolved jsonb;
  v_coupon_id uuid;
  v_applications jsonb := '[]'::jsonb;
  v_rec record;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'not_authenticated';
  END IF;

  SELECT value INTO v_features FROM public.settings WHERE key = 'features';
  IF COALESCE((v_features->>'dashboard_orders')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'feature_disabled';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';

  v_dining_mode := payload->>'dining_mode';
  IF v_dining_mode IS NULL OR v_dining_mode NOT IN ('dining', 'takeaway') THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_fulfillment := NULLIF(btrim(COALESCE(payload->>'fulfillment_type', '')), '');
  IF v_dining_mode = 'takeaway' THEN
    IF v_fulfillment IS NULL OR v_fulfillment NOT IN ('pickup', 'delivery') THEN
      v_fulfillment := 'pickup';
    END IF;
  ELSE
    v_fulfillment := NULL;
  END IF;

  v_table_number := NULLIF(btrim(COALESCE(payload->>'table_number', '')), '');
  v_customer_name := btrim(COALESCE(payload->>'customer_name', ''));
  v_customer_phone := NULLIF(btrim(COALESCE(payload->>'customer_phone', '')), '');
  v_delivery_address := NULL;
  v_delivery_address_details := NULLIF(btrim(COALESCE(payload->>'delivery_address_details', '')), '');
  v_delivery_location_id := NULL;
  v_notes := NULLIF(btrim(COALESCE(payload->>'notes', '')), '');
  v_locale := COALESCE(NULLIF(payload->>'locale', ''), 'en');
  IF v_locale NOT IN ('en', 'ar', 'fr', 'nl') THEN
    v_locale := 'en';
  END IF;
  v_coupon_code := NULLIF(upper(btrim(COALESCE(payload->>'coupon_code', ''))), '');

  IF payload ? 'delivery_location_id'
     AND payload->>'delivery_location_id' IS NOT NULL
     AND btrim(payload->>'delivery_location_id') <> '' THEN
    BEGIN
      v_delivery_location_id := (payload->>'delivery_location_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'address_required';
    END;
  END IF;

  IF v_customer_name = '' OR char_length(v_customer_name) > 200 THEN
    RAISE EXCEPTION 'name_required';
  END IF;

  IF v_customer_phone IS NOT NULL AND char_length(v_customer_phone) > 40 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' THEN
    IF v_delivery_location_id IS NULL THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    SELECT * INTO v_location
    FROM public.delivery_locations
    WHERE id = v_delivery_location_id
      AND is_active IS TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'address_required';
    END IF;

    v_delivery_fee := round(COALESCE(v_location.delivery_fee, 0), 2);

    v_location_name := CASE v_locale
      WHEN 'ar' THEN v_location.name_ar
      WHEN 'fr' THEN COALESCE(v_location.name_fr, v_location.name_en)
      WHEN 'nl' THEN COALESCE(v_location.name_nl, v_location.name_en)
      ELSE v_location.name_en
    END;

    v_delivery_address := v_location_name;
    IF v_delivery_address_details IS NOT NULL THEN
      v_delivery_address := v_delivery_address || E'\n' || v_delivery_address_details;
    END IF;
  END IF;

  IF v_delivery_address IS NOT NULL AND char_length(v_delivery_address) > 500 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  IF v_delivery_address_details IS NOT NULL AND char_length(v_delivery_address_details) > 400 THEN
    RAISE EXCEPTION 'invalid_payload';
  END IF;

  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);
  IF v_notes IS NOT NULL AND char_length(v_notes) > v_max_notes THEN
    RAISE EXCEPTION 'notes_too_long';
  END IF;

  IF jsonb_typeof(payload->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_item_count := jsonb_array_length(payload->'items');
  IF v_item_count IS NULL OR v_item_count < 1 OR v_item_count > 50 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  v_tax_rate := COALESCE((v_restaurant->>'tax_rate')::numeric, 15);
  v_service_rate := COALESCE((v_restaurant->>'service_charge_rate')::numeric, 10);
  v_apply_tax := COALESCE((v_restaurant->>'apply_tax')::boolean, true);
  v_apply_service := COALESCE((v_restaurant->>'apply_service_charge')::boolean, true);
  v_min_order := COALESCE((v_restaurant->>'minimum_order')::numeric, 0);
  IF v_dining_mode = 'takeaway' AND v_fulfillment = 'delivery' AND v_delivery_location_id IS NOT NULL THEN
    IF COALESCE((to_jsonb(v_location)->>'minimum_order')::numeric, 0) > 0 THEN
      v_min_order := (to_jsonb(v_location)->>'minimum_order')::numeric;
    END IF;
  END IF;
  v_currency := COALESCE(NULLIF(v_restaurant->>'currency', ''), 'EGP');
  v_prefix := upper(COALESCE(NULLIF(v_features->>'order_prefix', ''), 'ORD'));

  FOR v_rec IN
    SELECT
      e.value AS item,
      p.id AS product_id,
      p.name_ar,
      p.name_en,
      p.name_fr,
      p.name_nl,
      p.dining_price,
      p.takeaway_price,
      p.has_size_options,
      p.price_medium,
      p.price_family,
      p.size_small_enabled,
      p.size_medium_enabled,
      p.size_large_enabled,
      p.size_family_enabled,
      p.price_per_kg,
      p.is_available
    FROM jsonb_array_elements(payload->'items') WITH ORDINALITY AS e(value, ordinality)
    LEFT JOIN public.order_products p
      ON p.id = CASE
        WHEN (e.value->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (e.value->>'product_id')::uuid
        ELSE NULL
      END
    ORDER BY e.ordinality
  LOOP
    v_qty := COALESCE((v_rec.item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_rec.item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'medium', 'large', 'family') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    BEGIN
      v_weight := NULLIF((v_rec.item->>'weight_grams')::integer, 0);
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'invalid_payload';
    END;

    IF v_weight IS NOT NULL AND (v_weight < 1 OR v_weight > 10000) THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    IF v_rec.product_id IS NULL OR v_rec.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_rec.item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_weight IS NOT NULL AND v_rec.price_per_kg IS NOT NULL THEN
      v_unit := round(v_rec.price_per_kg * v_weight / 1000.0);
    ELSE
      v_unit := public.resolve_product_size_unit_price(
        v_rec.has_size_options,
        v_size,
        v_dining_mode,
        v_rec.dining_price,
        v_rec.takeaway_price,
        v_rec.price_medium,
        v_rec.price_family,
        v_rec.size_small_enabled,
        v_rec.size_medium_enabled,
        v_rec.size_large_enabled,
        v_rec.size_family_enabled
      );
    END IF;

    v_subtotal := v_subtotal + (v_unit * v_qty);

    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_rec.product_id,
        'name_ar', v_rec.name_ar,
        'name_en', v_rec.name_en,
        'name_fr', v_rec.name_fr,
        'name_nl', v_rec.name_nl,
        'quantity', v_qty,
        'unit_price', v_unit,
        'size_option', v_size,
        'weight_grams', v_weight,
        'notes', v_item_notes
      )
    );
  END LOOP;

  v_subtotal := round(v_subtotal, 2);
  IF v_min_order > 0 AND v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'min_order';
  END IF;

  IF COALESCE((v_features->>'coupons')::boolean, false) IS TRUE THEN
    v_resolved := public.evaluate_order_discounts(
      v_coupon_code, v_subtotal, v_customer_phone, true, v_lines
    );
    IF v_coupon_code IS NOT NULL
       AND COALESCE((v_resolved->>'valid')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION '%', COALESCE(v_resolved->>'error', 'invalid_coupon');
    END IF;
    IF COALESCE((v_resolved->>'valid')::boolean, false) IS TRUE THEN
      v_discount := COALESCE((v_resolved->>'discount_amount')::numeric, 0);
      v_coupon_id := NULLIF(v_resolved->>'coupon_id', '')::uuid;
      v_coupon_code := NULLIF(v_resolved->>'code', '');
      v_applications := COALESCE(v_resolved->'applications', '[]'::jsonb);
    END IF;
  ELSIF v_coupon_code IS NOT NULL THEN
    RAISE EXCEPTION 'invalid_coupon';
  END IF;

  v_taxable := round(v_subtotal - v_discount, 2);
  IF v_apply_tax THEN
    v_tax := round(v_taxable * (v_tax_rate / 100.0), 2);
  END IF;
  IF v_apply_service THEN
    v_service := round(v_taxable * (v_service_rate / 100.0), 2);
  END IF;
  v_total := round(v_taxable + v_tax + v_service + v_delivery_fee, 2);

  v_order_number := v_prefix || '-' || lpad(nextval('public.order_number_seq')::text, 4, '0');

  INSERT INTO public.orders (
    order_number, status, dining_mode, fulfillment_type, table_number,
    customer_name, customer_phone, delivery_address, delivery_location_id, notes,
    subtotal, tax, service, discount_amount, coupon_id, coupon_code,
    delivery_fee, total, currency, whatsapp_sent, locale
  ) VALUES (
    v_order_number, 'new', v_dining_mode, v_fulfillment, v_table_number,
    v_customer_name, v_customer_phone, v_delivery_address, v_delivery_location_id, v_notes,
    v_subtotal, v_tax, v_service, v_discount, v_coupon_id, v_coupon_code,
    v_delivery_fee, v_total, v_currency, true, v_locale
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, product_id, name_ar, name_en, name_fr, name_nl,
    quantity, unit_price, size_option, weight_grams, notes
  )
  SELECT
    v_order_id,
    x.product_id,
    x.name_ar,
    x.name_en,
    x.name_fr,
    x.name_nl,
    x.quantity,
    x.unit_price,
    x.size_option,
    x.weight_grams,
    x.notes
  FROM jsonb_to_recordset(v_lines) AS x(
    product_id uuid,
    name_ar text,
    name_en text,
    name_fr text,
    name_nl text,
    quantity integer,
    unit_price numeric,
    size_option text,
    weight_grams integer,
    notes text
  );

  IF jsonb_typeof(v_applications) = 'array' AND jsonb_array_length(v_applications) > 0 THEN
    INSERT INTO public.coupon_redemptions (
      coupon_id, order_id, code_snapshot, discount_amount, phone_key
    )
    SELECT
      (x->>'coupon_id')::uuid,
      v_order_id,
      x->>'code',
      (x->>'discount_amount')::numeric,
      v_customer_phone
    FROM jsonb_array_elements(v_applications) AS x;

    UPDATE public.coupons c
    SET redeemed_count = c.redeemed_count + 1
    FROM jsonb_array_elements(v_applications) AS x
    WHERE c.id = (x->>'coupon_id')::uuid;
  END IF;

  RETURN jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'tax', v_tax,
    'service', v_service,
    'discount_amount', v_discount,
    'coupon_code', v_coupon_code,
    'delivery_fee', v_delivery_fee,
    'total', v_total,
    'currency', v_currency
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.append_items_to_order(
  p_order_id uuid,
  p_items jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_max_notes integer;
  v_qty integer;
  v_size text;
  v_weight integer;
  v_unit numeric;
  v_item_notes text;
  v_rec record;
  v_added integer := 0;
  v_restaurant jsonb;
BEGIN
  v_order := public.assert_order_editable(p_order_id);

  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  IF jsonb_array_length(p_items) IS NULL OR jsonb_array_length(p_items) < 1 THEN
    RAISE EXCEPTION 'empty_cart';
  END IF;

  IF (
    SELECT count(*)
    FROM public.order_items
    WHERE order_id = p_order_id
  ) + jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION 'too_many_items';
  END IF;

  SELECT value INTO v_restaurant FROM public.settings WHERE key = 'restaurant';
  v_max_notes := COALESCE((v_restaurant->>'max_order_notes_length')::integer, 200);

  FOR v_rec IN
    SELECT
      e.value AS item,
      p.id AS product_id,
      p.name_ar,
      p.name_en,
      p.name_fr,
      p.name_nl,
      p.dining_price,
      p.takeaway_price,
      p.has_size_options,
      p.price_medium,
      p.price_family,
      p.size_small_enabled,
      p.size_medium_enabled,
      p.size_large_enabled,
      p.size_family_enabled,
      p.price_per_kg,
      p.is_available
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(value, ordinality)
    LEFT JOIN public.order_products p
      ON p.id = CASE
        WHEN (e.value->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (e.value->>'product_id')::uuid
        ELSE NULL
      END
    ORDER BY e.ordinality
  LOOP
    v_qty := COALESCE((v_rec.item->>'quantity')::integer, 0);
    IF v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    v_size := NULLIF(v_rec.item->>'size_option', '');
    IF v_size IS NOT NULL AND v_size NOT IN ('small', 'medium', 'large', 'family') THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    BEGIN
      v_weight := NULLIF((v_rec.item->>'weight_grams')::integer, 0);
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'invalid_payload';
    END;

    IF v_weight IS NOT NULL AND (v_weight < 1 OR v_weight > 10000) THEN
      RAISE EXCEPTION 'invalid_payload';
    END IF;

    IF v_rec.product_id IS NULL OR v_rec.is_available IS NOT TRUE THEN
      RAISE EXCEPTION 'product_unavailable';
    END IF;

    v_item_notes := NULLIF(btrim(COALESCE(v_rec.item->>'notes', '')), '');
    IF v_item_notes IS NOT NULL AND char_length(v_item_notes) > v_max_notes THEN
      RAISE EXCEPTION 'notes_too_long';
    END IF;

    IF v_weight IS NOT NULL AND v_rec.price_per_kg IS NOT NULL THEN
      v_unit := round(v_rec.price_per_kg * v_weight / 1000.0);
    ELSE
      v_unit := public.resolve_product_size_unit_price(
        v_rec.has_size_options,
        v_size,
        v_order.dining_mode,
        v_rec.dining_price,
        v_rec.takeaway_price,
        v_rec.price_medium,
        v_rec.price_family,
        v_rec.size_small_enabled,
        v_rec.size_medium_enabled,
        v_rec.size_large_enabled,
        v_rec.size_family_enabled
      );
    END IF;

    INSERT INTO public.order_items (
      order_id, product_id, name_ar, name_en, name_fr, name_nl,
      quantity, unit_price, size_option, weight_grams, notes
    ) VALUES (
      p_order_id,
      v_rec.product_id,
      v_rec.name_ar,
      v_rec.name_en,
      v_rec.name_fr,
      v_rec.name_nl,
      v_qty,
      v_unit,
      v_size,
      v_weight,
      v_item_notes
    );

    v_added := v_added + 1;
  END LOOP;

  PERFORM public.recalculate_order_totals(p_order_id);

  RETURN jsonb_build_object('order_id', p_order_id, 'added', v_added);
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_product_size_unit_price(boolean, text, text, numeric, numeric, numeric, numeric, boolean, boolean, boolean, boolean) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.resolve_product_size_unit_price(boolean, text, text, numeric, numeric, numeric, numeric, boolean, boolean, boolean, boolean) TO anon, authenticated;

COMMENT ON FUNCTION public.resolve_product_size_unit_price(boolean, text, text, numeric, numeric, numeric, numeric, boolean, boolean, boolean, boolean) IS 'Resolve unit price for a product size; validates enabled flags (Ala Keefak extended sizes).';


-- ===== bryani: service_role access to everything this migration owns =====
DO $$
DECLARE
  r record;
  v_owner oid := (SELECT oid FROM pg_roles WHERE rolname = current_user);
BEGIN
  FOR r IN
    SELECT c.relname, c.relkind
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relowner = v_owner AND c.relkind IN ('r', 'v', 'S')
  LOOP
    IF r.relkind = 'S' THEN
      EXECUTE format('GRANT ALL ON SEQUENCE public.%I TO service_role', r.relname);
    ELSE
      EXECUTE format('GRANT ALL ON public.%I TO service_role', r.relname);
    END IF;
  END LOOP;
  FOR r IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proowner = v_owner
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', r.sig);
  END LOOP;
END
$$;
