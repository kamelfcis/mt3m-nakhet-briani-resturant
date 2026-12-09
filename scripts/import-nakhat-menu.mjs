/**
 * Idempotent import of the Nakhat Al Biryani menu from data/menu-import.json.
 *
 * Usage:
 *   node scripts/import-nakhat-menu.mjs [--dry-run] [--settings]
 *        [--images <dir>] [--logo <file>] [--env .env.local]
 *
 * Categories are matched by name_ar, products by (category, name_ar), so re-running
 * updates rows in place. Products with a null price are imported with
 * is_available=false (hidden from the public menu) and price 0.
 * --images <dir> uploads IMG-20261206-<id>-*.jpg posters (resized to WebP) to the
 * `products` bucket at a stable path and sets image_url; without it image_url is left as is.
 */
import { createClient } from '@supabase/supabase-js';
import { readFileSync, readdirSync } from 'node:fs';
import { resolve, join } from 'node:path';
import sharp from 'sharp';

const args = process.argv.slice(2);
const flag = (name) => args.includes(name);
const option = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};

const DRY_RUN = flag('--dry-run');
const UPDATE_SETTINGS = flag('--settings');
const IMAGES_DIR = option('--images');
const LOGO_FILE = option('--logo');
const ENV_FILE = option('--env') || '.env.local';

function loadEnv(file) {
  const env = {};
  try {
    for (const line of readFileSync(file, 'utf8').split(/\r?\n/)) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith('#')) continue;
      const eq = trimmed.indexOf('=');
      if (eq < 0) continue;
      let val = trimmed.slice(eq + 1);
      if (/^(["']).*\1$/.test(val)) val = val.slice(1, -1);
      env[trimmed.slice(0, eq)] = val;
    }
  } catch {
    // env file is optional when variables are exported
  }
  return env;
}

const fileEnv = loadEnv(resolve(process.cwd(), ENV_FILE));
const url = process.env.NEXT_PUBLIC_SUPABASE_URL || fileEnv.NEXT_PUBLIC_SUPABASE_URL;
const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY || fileEnv.SUPABASE_SERVICE_ROLE_KEY;
if (!url || !serviceKey)
  throw new Error('NEXT_PUBLIC_SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY missing');
if (!url.includes('bryani'))
  throw new Error(`Refusing import: ${url} is not the Nakhat Al Biryani API`);

const menu = JSON.parse(readFileSync(resolve(process.cwd(), 'data/menu-import.json'), 'utf8'));
const supabase = createClient(url, serviceKey, { auth: { persistSession: false } });

function must({ data, error }, what) {
  if (error) throw new Error(`${what}: ${error.message}`);
  return data;
}

const imageFiles = IMAGES_DIR ? readdirSync(IMAGES_DIR) : [];
function findImage(id) {
  const match = imageFiles.find(
    (name) => name.startsWith(`IMG-20261206-${id}-`) || name.startsWith(`IMG-20261206-${id}.`)
  );
  if (!match) throw new Error(`Image ${id} not found in ${IMAGES_DIR}`);
  return join(IMAGES_DIR, match);
}

async function uploadWebp(bucket, path, file, { maxSize = 1200, quality = 80 } = {}) {
  const body = await sharp(file)
    .rotate()
    .resize({ width: maxSize, height: maxSize, fit: 'inside', withoutEnlargement: true })
    .webp({ quality })
    .toBuffer();
  if (DRY_RUN) return `(dry-run) ${bucket}/${path} ${Math.round(body.length / 1024)}KB`;
  must(
    await supabase.storage.from(bucket).upload(path, body, {
      contentType: 'image/webp',
      cacheControl: '31536000',
      upsert: true,
    }),
    `upload ${bucket}/${path}`
  );
  return supabase.storage.from(bucket).getPublicUrl(path).data.publicUrl;
}

async function upsertRow(table, match, payload) {
  if (Object.values(match).some((value) => String(value).startsWith('(new '))) {
    return { id: `(new ${table})`, created: true };
  }
  let query = supabase.from(table).select('id');
  for (const [key, value] of Object.entries(match)) query = query.eq(key, value);
  const existing = must(await query, `select ${table}`);
  if (existing.length > 1) throw new Error(`Duplicate ${table} rows for ${JSON.stringify(match)}`);
  if (DRY_RUN) return { id: existing[0]?.id ?? `(new ${table})`, created: !existing.length };
  if (existing.length) {
    must(await supabase.from(table).update(payload).eq('id', existing[0].id), `update ${table}`);
    return { id: existing[0].id, created: false };
  }
  const inserted = must(
    await supabase
      .from(table)
      .insert({ ...match, ...payload })
      .select('id'),
    `insert ${table}`
  );
  return { id: inserted[0].id, created: true };
}

async function syncSizes(productId, sizes) {
  if (DRY_RUN || String(productId).startsWith('(')) return;
  must(await supabase.from('product_sizes').delete().eq('product_id', productId), 'delete sizes');
  if (!sizes?.length) return;
  const rows = sizes.map((size, index) => ({
    product_id: productId,
    sort_order: index,
    code: size.code,
    label_ar: size.label_ar,
    label_en: size.label_en,
    price: size.price,
    is_enabled: true,
    is_sold_out: false,
  }));
  must(await supabase.from('product_sizes').insert(rows), 'insert sizes');
}

const report = { categories: 0, created: 0, updated: 0, hidden: [], images: 0 };

for (const [catIndex, category] of menu.categories.entries()) {
  const cat = await upsertRow(
    'categories',
    { name_ar: category.name_ar },
    { name_en: category.name_en, sort_order: catIndex + 1, is_visible: true }
  );
  report.categories += 1;

  for (const [index, product] of category.products.entries()) {
    const sizePrices = (product.sizes ?? []).map((size) => size.price);
    const price = sizePrices.length ? Math.min(...sizePrices) : product.price;
    const priced = price != null;
    const payload = {
      name_en: product.name_en,
      description_ar: product.description_ar ?? null,
      description_en: product.description_en ?? null,
      dining_price: priced ? price : 0,
      takeaway_price: priced ? price : 0,
      is_available: priced,
      sort_order: index + 1,
    };
    if (IMAGES_DIR && product.image) {
      payload.image_url = await uploadWebp(
        'products',
        `menu/${product.key}.webp`,
        findImage(product.image)
      );
      report.images += 1;
    }
    const row = await upsertRow(
      'products',
      { category_id: cat.id, name_ar: product.name_ar },
      payload
    );
    await syncSizes(row.id, product.sizes);
    report[row.created ? 'created' : 'updated'] += 1;
    if (!priced) report.hidden.push(`${product.name_ar} / ${product.name_en}`);
    console.log(
      `${row.created ? '+' : '~'} [${category.name_en}] ${product.name_en} — ${priced ? `${price} ${menu.currency}` : 'NO PRICE (hidden)'}`
    );
  }
}

if (UPDATE_SETTINGS || LOGO_FILE) {
  const current = must(
    await supabase.from('settings').select('value').eq('key', 'restaurant').maybeSingle(),
    'select settings'
  );
  const value = { ...(current?.value ?? {}) };
  if (UPDATE_SETTINGS) Object.assign(value, menu.restaurant);
  if (LOGO_FILE) {
    value.logo_url = await uploadWebp('logos', 'nakhat-albiryani-logo.webp', LOGO_FILE, {
      maxSize: 512,
      quality: 90,
    });
  }
  if (!DRY_RUN) {
    must(
      await supabase.from('settings').update({ value }).eq('key', 'restaurant'),
      'update settings'
    );
  }
  console.log(
    'settings.restaurant updated',
    JSON.stringify({ ...menu.restaurant, logo_url: value.logo_url })
  );
}

console.log(JSON.stringify(report, null, 2));
