export const tenant = process.env.NEXT_PUBLIC_TENANT?.trim().toLowerCase();

const siteUrl = process.env.NEXT_PUBLIC_SITE_URL?.trim() ?? '';
const appUrl = process.env.NEXT_PUBLIC_APP_URL?.trim() ?? '';
const biryaniHostPattern = /nakhat-albiryani|nakhet-briani|bryani\.engazqr\.com/i;

export const isOstolTenant = tenant === 'ostol';
export const isNakhatAlBiryaniTenant = tenant === 'nakhat-albiryani';

/** Restaurant link-page behavior follows the local Nakhat Al Biryani host or the legacy Makhboz host. */
export const isNakhatAlBiryaniHost =
  biryaniHostPattern.test(siteUrl) ||
  biryaniHostPattern.test(appUrl) ||
  /makhboz\.engazqr\.com/i.test(siteUrl) ||
  /makhboz\.engazqr\.com/i.test(appUrl);

/** Ostol production is identified by host when NEXT_PUBLIC_TENANT is stale. */
export const isOstolHost =
  isNakhatAlBiryaniHost || /ostol-seafood/i.test(siteUrl) || /ostol-seafood/i.test(appUrl);

export const showLinkPage =
  isNakhatAlBiryaniTenant ||
  isNakhatAlBiryaniHost ||
  isOstolTenant ||
  isOstolHost ||
  process.env.NEXT_PUBLIC_ENABLE_LINK_PAGE === 'true';

/** Restaurant / link-page layout — not ecommerce. */
export const isOstolSite = process.env.NEXT_PUBLIC_STORE_MODE !== 'ecommerce' && showLinkPage;

export const THEME_STORAGE_KEY = isNakhatAlBiryaniHost || isNakhatAlBiryaniTenant
  ? 'nakhat-albiryani-theme'
  : isOstolSite
    ? 'ostol-seafood-theme'
    : 'nakhat-albiryani-theme';

export const OSTOL_ONLY_DASHBOARD_NAV_KEYS = new Set(['linkPage']);

export const LINK_PAGE_DASHBOARD_PATH = '/dashboard/link-page';
