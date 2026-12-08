#!/usr/bin/env node
/**
 * Generate scripts/makhboz-menu-seed.sql from structured Makhboz menu data.
 */
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';

const __dirname = dirname(fileURLToPath(import.meta.url));
const OUT = join(__dirname, 'makhboz-menu-seed.sql');

/** @typedef {{ name_ar: string, name_en: string, price?: number, m?: number, l?: number, s?: number, l_only?: number }} Item */

/** @type {{ name_ar: string, name_en: string, items: Item[] }[]} */
const MENU = [
  {
    name_ar: 'بيتزا',
    name_en: 'Pizza',
    items: [
      { name_ar: 'فراخ', name_en: 'Chicken', m: 210, l: 300 },
      { name_ar: 'شيش طاووق', name_en: 'Shish Tawook', m: 220, l: 300 },
      { name_ar: 'فراخ كريسبي', name_en: 'Crispy Chicken', m: 230, l: 340 },
      { name_ar: 'فراخ باربيكيو', name_en: 'BBQ Chicken', m: 230, l: 340 },
      { name_ar: 'فراخ رانش', name_en: 'Ranch Chicken', m: 230, l: 340 },
      { name_ar: 'فراخ كوردن بلو', name_en: 'Chicken Cordon Bleu', m: 250, l: 390 },
      { name_ar: 'لحمة مفرومة بلدي', name_en: 'Minced Meat', m: 210, l: 310 },
      { name_ar: 'سجق شرقي', name_en: 'Oriental Sausage', m: 170, l: 255 },
      { name_ar: 'سجق بلدي', name_en: 'Baladi Sausage', m: 190, l: 290 },
      { name_ar: 'سوسيس', name_en: 'Sausage', m: 160, l: 260 },
      { name_ar: 'سجق كيري', name_en: 'Sausage with Kiri', m: 190, l: 300 },
      { name_ar: 'بسطرمة كيري', name_en: 'Pastrami with Kiri', m: 230, l: 340 },
      { name_ar: 'سجق بسطرمة كيري', name_en: 'Sausage & Pastrami with Kiri', m: 260, l: 390 },
      { name_ar: 'تونة', name_en: 'Tuna', m: 230, l: 330 },
      { name_ar: 'جمبري رانش', name_en: 'Shrimp Ranch', m: 290, l: 430 },
      { name_ar: 'سي رانش', name_en: 'Sea Ranch', m: 310, l: 450 },
      { name_ar: 'مارجريتا', name_en: 'Margherita', m: 130, l: 200 },
      { name_ar: 'خضروات', name_en: 'Vegetables', m: 140, l: 210 },
      { name_ar: 'ميكس جبن (كيري - موتزاريلا - شيدر - رومي)', name_en: 'Cheese Mix', m: 190, l: 290 },
      { name_ar: 'ميكس فراخ (شيش - شاورما فراخ - كريسبي)', name_en: 'Chicken Mix', m: 260, l: 370 },
      { name_ar: 'ميكس لحوم (لحمة - سوسيس - بسطرمة - سجق)', name_en: 'Meat Mix', m: 240, l: 340 },
      { name_ar: 'سوبر ميجا (ميكس جبن - استربس)', name_en: 'Super Mega', m: 230, l: 350 },
      { name_ar: 'مخبوزة (ستافت - كيري - سلامي - شاورما فراخ)', name_en: 'Makhboza Special', l_only: 400 },
      { name_ar: 'إضافة (سجق شرقي - سوسيس - لحمة مفرومة)', name_en: 'Add-on: Oriental sausage, sausage, minced meat', m: 40, l: 60 },
      { name_ar: 'إضافة (سجق بلدي - بسطرمة - سلامي)', name_en: 'Add-on: Baladi sausage, pastrami, salami', m: 50, l: 80 },
      { name_ar: 'إضافة (كريسبي - تركي مدخن)', name_en: 'Add-on: Crispy, smoked turkey', m: 50, l: 80 },
      { name_ar: 'إضافة (شيش طاووق - فراخ)', name_en: 'Add-on: Shish tawook, chicken', m: 40, l: 70 },
      { name_ar: 'إضافة (كيري - شيدر)', name_en: 'Add-on: Kiri, cheddar', m: 20, l: 30 },
      { name_ar: 'إضافة (جبنة موتزاريلا)', name_en: 'Add-on: Mozzarella', m: 50, l: 80 },
      { name_ar: 'إضافة (جمبري - تونة)', name_en: 'Add-on: Shrimp, tuna', m: 60, l: 100 },
    ],
  },
  {
    name_ar: 'كريب حادق',
    name_en: 'Savory Crepe',
    items: [
      { name_ar: 'فراخ', name_en: 'Chicken', price: 150 },
      { name_ar: 'شيش طاووق', name_en: 'Shish Tawook', price: 140 },
      { name_ar: 'فاهيتا', name_en: 'Fajita', price: 150 },
      { name_ar: 'فراخ كريسبي', name_en: 'Crispy Chicken', price: 190 },
      { name_ar: 'فراخ كوردن بلو', name_en: 'Chicken Cordon Bleu', price: 190 },
      { name_ar: 'تكساس برجر', name_en: 'Texas Burger', price: 140 },
      { name_ar: 'سوسيس', name_en: 'Sausage', price: 130 },
      { name_ar: 'سجق بلدي', name_en: 'Baladi Sausage', price: 135 },
      { name_ar: 'بسطرمة كيري', name_en: 'Pastrami with Kiri', price: 170 },
      { name_ar: 'بطاطس موتزاريلا', name_en: 'Mozzarella Fries', price: 75 },
      { name_ar: 'بطاطس بصوص الشيدر', name_en: 'Cheddar Sauce Fries', price: 90 },
      { name_ar: 'ميكس فراخ (شيش - شاورما فراخ - كريسبي)', name_en: 'Chicken Mix', price: 200 },
      { name_ar: 'ميكس لحوم (لحمة - برجر - سجق)', name_en: 'Meat Mix', price: 200 },
      { name_ar: 'ميكس جبن (كيري - موتزاريلا - شيدر)', name_en: 'Cheese Mix', price: 150 },
      { name_ar: 'حدوتة (شيش - سلامي - كيري)', name_en: 'Hadouta', price: 180 },
      { name_ar: 'مخبوز (كريسبي - بسطرمة - كيري - شيدر)', name_en: 'Makhboz Crepe', price: 200 },
      { name_ar: 'الجوكر (كريسبي - برجر - تكساس)', name_en: 'The Joker', price: 180 },
      { name_ar: 'إضافة (وش جبنة - موتزاريلا - شيدر)', name_en: 'Add-on: Cheese layer', price: 30 },
      { name_ar: 'إضافة (سجق - لحمة مفرومة)', name_en: 'Add-on: Sausage, minced meat', price: 40 },
      { name_ar: 'إضافة (برجر - بسطرمة)', name_en: 'Add-on: Burger, pastrami', price: 40 },
      { name_ar: 'إضافة (فراخ - شيش طاووق)', name_en: 'Add-on: Chicken, shish tawook', price: 50 },
      { name_ar: 'إضافة (فراخ كريسبي)', name_en: 'Add-on: Crispy chicken', price: 50 },
    ],
  },
  {
    name_ar: 'كريب حلو',
    name_en: 'Sweet Crepe',
    items: [
      { name_ar: 'شيكولاتة', name_en: 'Chocolate', price: 90 },
      { name_ar: 'لوتس', name_en: 'Lotus', price: 100 },
      { name_ar: 'بيستاشيو', name_en: 'Pistachio', price: 150 },
      { name_ar: 'شيكولاتة موز', name_en: 'Chocolate Banana', price: 100 },
      { name_ar: 'شوكو ميكس', name_en: 'Choco Mix', price: 110 },
    ],
  },
  {
    name_ar: 'فطير اسكندراني',
    name_en: 'Alexandrian Fatayer',
    items: [
      { name_ar: 'فراخ', name_en: 'Chicken', m: 250, l: 360 },
      { name_ar: 'شيش طاووق', name_en: 'Shish Tawook', m: 260, l: 370 },
      { name_ar: 'فراخ كريسبي', name_en: 'Crispy Chicken', m: 270, l: 380 },
      { name_ar: 'فراخ باربيكيو', name_en: 'BBQ Chicken', m: 260, l: 370 },
      { name_ar: 'فراخ رانش', name_en: 'Ranch Chicken', m: 260, l: 370 },
      { name_ar: 'فراخ كوردن بلو', name_en: 'Chicken Cordon Bleu', m: 280, l: 390 },
      { name_ar: 'لحمة مفرومة بلدي', name_en: 'Minced Meat', m: 230, l: 340 },
      { name_ar: 'سجق شرقي', name_en: 'Oriental Sausage', m: 190, l: 290 },
      { name_ar: 'سجق بلدي', name_en: 'Baladi Sausage', m: 210, l: 320 },
      { name_ar: 'سوسيس', name_en: 'Sausage', m: 190, l: 290 },
      { name_ar: 'سجق كيري', name_en: 'Sausage with Kiri', m: 210, l: 330 },
      { name_ar: 'بسطرمة كيري', name_en: 'Pastrami with Kiri', m: 250, l: 360 },
      { name_ar: 'سجق بسطرمة كيري', name_en: 'Sausage & Pastrami with Kiri', m: 280, l: 390 },
      { name_ar: 'تونة', name_en: 'Tuna', m: 220, l: 330 },
      { name_ar: 'جمبري رانش', name_en: 'Shrimp Ranch', m: 360, l: 480 },
      { name_ar: 'سي رانش', name_en: 'Sea Ranch', m: 380, l: 510 },
      { name_ar: 'ميكس جبن (كيري - موتزاريلا - شيدر - رومي)', name_en: 'Cheese Mix', m: 205, l: 295 },
      { name_ar: 'ميكس فراخ (شيش - شاورما فراخ - كريسبي)', name_en: 'Chicken Mix', m: 280, l: 390 },
      { name_ar: 'ميكس لحوم (لحمة - سوسيس - بسطرمة - سجق)', name_en: 'Meat Mix', m: 280, l: 380 },
      { name_ar: 'إضافة (سجق شرقي - سوسيس - لحمة مفرومة)', name_en: 'Add-on: Oriental sausage, sausage, minced meat', m: 40, l: 60 },
      { name_ar: 'إضافة (سجق بلدي - بسطرمة - سلامي)', name_en: 'Add-on: Baladi sausage, pastrami, salami', m: 40, l: 60 },
      { name_ar: 'إضافة (كريسبي - تركي مدخن)', name_en: 'Add-on: Crispy, smoked turkey', m: 50, l: 80 },
      { name_ar: 'إضافة (شيش طاووق - فراخ)', name_en: 'Add-on: Shish tawook, chicken', m: 40, l: 70 },
      { name_ar: 'إضافة (كيري - شيدر)', name_en: 'Add-on: Kiri, cheddar', m: 20, l: 30 },
      { name_ar: 'إضافة (جبنة موتزاريلا)', name_en: 'Add-on: Mozzarella', m: 50, l: 80 },
      { name_ar: 'إضافة (جمبري - تونة)', name_en: 'Add-on: Shrimp, tuna', m: 60, l: 100 },
    ],
  },
  {
    name_ar: 'فطير شرقي',
    name_en: 'Oriental Fatayer',
    items: [
      { name_ar: 'فراخ', name_en: 'Chicken', m: 265, l: 375 },
      { name_ar: 'شيش طاووق', name_en: 'Shish Tawook', m: 275, l: 385 },
      { name_ar: 'فراخ كريسبي', name_en: 'Crispy Chicken', m: 285, l: 395 },
      { name_ar: 'فراخ باربيكيو', name_en: 'BBQ Chicken', m: 275, l: 385 },
      { name_ar: 'فراخ رانش', name_en: 'Ranch Chicken', m: 275, l: 385 },
      { name_ar: 'فراخ كوردن بلو', name_en: 'Chicken Cordon Bleu', m: 285, l: 395 },
      { name_ar: 'لحمة مفرومة بلدي', name_en: 'Minced Meat', m: 245, l: 355 },
      { name_ar: 'سجق شرقي', name_en: 'Oriental Sausage', m: 205, l: 305 },
      { name_ar: 'سجق بلدي', name_en: 'Baladi Sausage', m: 225, l: 335 },
      { name_ar: 'سوسيس', name_en: 'Sausage', m: 205, l: 305 },
      { name_ar: 'سجق كيري', name_en: 'Sausage with Kiri', m: 225, l: 335 },
      { name_ar: 'بسطرمة كيري', name_en: 'Pastrami with Kiri', m: 265, l: 375 },
      { name_ar: 'سجق بسطرمة كيري', name_en: 'Sausage & Pastrami with Kiri', m: 295, l: 405 },
      { name_ar: 'تونة', name_en: 'Tuna', m: 235, l: 345 },
      { name_ar: 'جمبري رانش', name_en: 'Shrimp Ranch', m: 375, l: 495 },
      { name_ar: 'سي رانش', name_en: 'Sea Ranch', m: 395, l: 530 },
      { name_ar: 'ميكس جبن (كيري - موتزاريلا - شيدر - رومي)', name_en: 'Cheese Mix', m: 220, l: 310 },
      { name_ar: 'ميكس فراخ (شيش - شاورما فراخ - كريسبي)', name_en: 'Chicken Mix', m: 295, l: 405 },
      { name_ar: 'ميكس لحوم (لحمة - سوسيس - بسطرمة - سجق)', name_en: 'Meat Mix', m: 295, l: 395 },
    ],
  },
  {
    name_ar: 'فطير مشلتت',
    name_en: 'Meshaltet Fatayer',
    items: [
      { name_ar: 'مشلتت (جبنة قديمة - عسل أبيض - قشطة)', name_en: 'Meshaltet', s: 150, m: 230, l: 300 },
    ],
  },
  {
    name_ar: 'ملفوف',
    name_en: 'Wraps',
    items: [
      { name_ar: 'فراخ', name_en: 'Chicken', price: 230 },
      { name_ar: 'شيش طاووق', name_en: 'Shish Tawook', price: 240 },
      { name_ar: 'فراخ كريسبي', name_en: 'Crispy Chicken', price: 250 },
      { name_ar: 'فراخ كوردن بلو', name_en: 'Chicken Cordon Bleu', price: 260 },
      { name_ar: 'لحمة مفرومة بلدي', name_en: 'Minced Meat', price: 200 },
      { name_ar: 'سجق شرقي', name_en: 'Oriental Sausage', price: 160 },
      { name_ar: 'سجق بلدي', name_en: 'Baladi Sausage', price: 190 },
      { name_ar: 'سوسيس', name_en: 'Sausage', price: 190 },
      { name_ar: 'سجق كيري', name_en: 'Sausage with Kiri', price: 170 },
      { name_ar: 'بسطرمة كيري', name_en: 'Pastrami with Kiri', price: 220 },
      { name_ar: 'سجق بسطرمة كيري', name_en: 'Sausage & Pastrami with Kiri', price: 250 },
      { name_ar: 'جمبري رانش', name_en: 'Shrimp Ranch', price: 350 },
      { name_ar: 'سي رانش', name_en: 'Sea Ranch', price: 360 },
      { name_ar: 'ميكس جبن (كيري - موتزاريلا - شيدر - رومي)', name_en: 'Cheese Mix', price: 185 },
      { name_ar: 'ميكس فراخ (شيش - شاورما فراخ - كريسبي)', name_en: 'Chicken Mix', price: 260 },
      { name_ar: 'ميكس لحوم (لحمة - سوسيس - بسطرمة - سجق)', name_en: 'Meat Mix', price: 250 },
    ],
  },
  {
    name_ar: 'سناكس ومشروبات',
    name_en: 'Snacks & Drinks',
    items: [
      { name_ar: 'باكت بطاطس', name_en: 'Fries Packet', price: 40 },
      { name_ar: 'باكت بطاطس شيدر', name_en: 'Cheddar Fries Packet', price: 55 },
      { name_ar: 'علبة زنجراج (كريسبي - بطاطس - شيدر)', name_en: 'Zingraj Box', price: 110 },
      { name_ar: 'باكت بطاطس شيتوس (شيدر - شيتوس)', name_en: 'Cheetos Fries', price: 65 },
      { name_ar: 'إضافة صوص (BBQ - تكساس - رانش)', name_en: 'Add Sauce', price: 15 },
      { name_ar: 'براد شاي (يكفي 3)', name_en: 'Tea Pot', price: 50 },
      { name_ar: 'زجاجة مياه', name_en: 'Water Bottle', price: 15 },
      { name_ar: 'مياه غازية', name_en: 'Soft Drink', price: 25 },
    ],
  },
  {
    name_ar: 'فطير حلو',
    name_en: 'Sweet Fatayer',
    items: [
      { name_ar: 'سكر', name_en: 'Sugar', m: 60, l: 100 },
      { name_ar: 'بفاشة / جوز هند', name_en: 'Bafasha / Coconut', m: 70, l: 120 },
      { name_ar: 'كاستر', name_en: 'Custard', m: 90, l: 140 },
      { name_ar: 'كنافة وبسبوسة', name_en: 'Konafa & Basbousa', m: 130, l: 220 },
      { name_ar: 'قشطة وعسل', name_en: 'Cream & Honey', m: 140, l: 240 },
      { name_ar: 'شيكولاتة', name_en: 'Chocolate', m: 150, l: 360 },
      { name_ar: 'لوتس', name_en: 'Lotus', m: 160, l: 370 },
      { name_ar: 'بيستاشيو', name_en: 'Pistachio', m: 210, l: 320 },
      { name_ar: 'شيكولاتة بندق', name_en: 'Hazelnut Chocolate', m: 170, l: 280 },
      { name_ar: 'شوكو ميكس', name_en: 'Choco Mix', m: 170, l: 280 },
      { name_ar: 'شوكو لوتس', name_en: 'Choco Lotus', m: 170, l: 280 },
      { name_ar: 'فور سيزون', name_en: 'Four Season', m: 220, l: 320 },
      { name_ar: 'شوكو دي', name_en: 'Choco D', m: 250, l: 350 },
    ],
  },
  {
    name_ar: 'كاليزوني',
    name_en: 'Calzone',
    items: [
      { name_ar: 'فراخ', name_en: 'Chicken', price: 140 },
      { name_ar: 'لحمة مفرومة بلدي', name_en: 'Minced Meat', price: 130 },
      { name_ar: 'سجق شرقي', name_en: 'Oriental Sausage', price: 105 },
      { name_ar: 'سجق كيري', name_en: 'Sausage with Kiri', price: 140 },
      { name_ar: 'بسطرمة كيري', name_en: 'Pastrami with Kiri', price: 170 },
      { name_ar: 'ميكس جبن (كيري - موتزاريلا - شيدر - رومي)', name_en: 'Cheese Mix', price: 150 },
      { name_ar: 'ميكس فراخ (شيش - شاورما فراخ - كريسبي)', name_en: 'Chicken Mix', price: 170 },
      { name_ar: 'ميكس لحوم (لحمة - سوسيس - بسطرمة - سجق)', name_en: 'Meat Mix', price: 180 },
    ],
  },
];

function esc(s) {
  return s.replace(/'/g, "''");
}

const categoryIds = MENU.map(() => randomUUID());
const productRows = [];
const sizeRows = [];
let productCount = 0;
let sizeCount = 0;

MENU.forEach((cat, catIdx) => {
  const catId = categoryIds[catIdx];
  cat.items.forEach((item, itemIdx) => {
    const productId = randomUUID();
    productCount += 1;
    let dining = 0;
    let takeaway = 0;

    if (item.price != null) {
      dining = takeaway = item.price;
    } else if (item.l_only != null) {
      dining = takeaway = item.l_only;
    } else if (item.s != null && item.m != null && item.l != null) {
      dining = item.m;
      takeaway = item.l;
    } else if (item.m != null && item.l != null) {
      dining = item.m;
      takeaway = item.l;
    }

    productRows.push({
      id: productId,
      categoryId: catId,
      name_ar: item.name_ar,
      name_en: item.name_en,
      dining,
      takeaway,
      sort: itemIdx,
    });

    if (item.l_only != null) {
      sizeRows.push({ productId, code: 'l', label_ar: 'كبير', label_en: 'Large', price: item.l_only, sort: 2 });
      sizeCount += 1;
    } else if (item.s != null && item.m != null && item.l != null) {
      sizeRows.push({ productId, code: 's', label_ar: 'صغير', label_en: 'Small', price: item.s, sort: 0 });
      sizeRows.push({ productId, code: 'm', label_ar: 'وسط', label_en: 'Medium', price: item.m, sort: 1 });
      sizeRows.push({ productId, code: 'l', label_ar: 'كبير', label_en: 'Large', price: item.l, sort: 2 });
      sizeCount += 3;
    } else if (item.m != null && item.l != null) {
      sizeRows.push({ productId, code: 'm', label_ar: 'وسط', label_en: 'Medium', price: item.m, sort: 1 });
      sizeRows.push({ productId, code: 'l', label_ar: 'كبير', label_en: 'Large', price: item.l, sort: 2 });
      sizeCount += 2;
    }
  });
});

const lines = [];
lines.push('-- Makhboz menu seed (schema-only tenant). No secrets.');
lines.push('BEGIN;');
lines.push('');
lines.push('-- Ensure empty catalog');
lines.push('DELETE FROM public.product_sizes;');
lines.push('DELETE FROM public.products;');
lines.push('DELETE FROM public.categories;');
lines.push('');

lines.push('-- Categories');
for (let i = 0; i < MENU.length; i++) {
  const cat = MENU[i];
  lines.push(
    `INSERT INTO public.categories (id, name_ar, name_en, sort_order, is_visible) VALUES ('${categoryIds[i]}', '${esc(cat.name_ar)}', '${esc(cat.name_en)}', ${i + 1}, true);`
  );
}
lines.push('');

lines.push('-- Products');
for (const p of productRows) {
  lines.push(
    `INSERT INTO public.products (id, category_id, name_ar, name_en, dining_price, takeaway_price, stock_qty, is_available, sort_order) VALUES ('${p.id}', '${p.categoryId}', '${esc(p.name_ar)}', '${esc(p.name_en)}', ${p.dining}, ${p.takeaway}, NULL, true, ${p.sort});`
  );
}
lines.push('');

lines.push('-- Product sizes');
for (const s of sizeRows) {
  lines.push(
    `INSERT INTO public.product_sizes (product_id, sort_order, code, label_ar, label_en, price, is_enabled, is_sold_out) VALUES ('${s.productId}', ${s.sort}, '${s.code}', '${esc(s.label_ar)}', '${esc(s.label_en)}', ${s.price}, true, false);`
  );
}
lines.push('');

lines.push('COMMIT;');
lines.push('');
lines.push(`-- Expected: ${MENU.length} categories, ${productCount} products, ${sizeCount} product_sizes`);

const sql = lines.join('\n');
writeFileSync(OUT, sql, 'utf8');
console.log(`Wrote ${OUT}`);
console.log(`Categories: ${MENU.length}, Products: ${productCount}, Sizes: ${sizeCount}`);
