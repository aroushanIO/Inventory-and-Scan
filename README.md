# Café: orders, stock and scanning

One website for the café, with three parts that share the same Supabase data:

| Page | Who | What it does |
|---|---|---|
| `/` | Customers | Order ahead (no prices shown, pay at the counter), then watch the order go Received → Preparing → Ready |
| `/staff/` | Staff | Take counter orders, scan a customer's receipt, run the orders board (online orders chime), and **Stock in**: scan a supplier pack's barcode or a whole invoice to add raw materials to stock |
| `/admin/` | Owner | What's on hand, what's been used, what to reorder; stock counts, waste, reorder levels, units; sales; history; menu on/off; online orders on/off |

Live site: `https://abhishekroushan1441.github.io/inventory-and-scan/` (GitHub Pages from `main`, root).

## How stock works

- **In:** staff scan the barcode on a delivery pack. The first time, they pick which item it is and how much one pack holds (from the materials list); after that the barcode is remembered. Packs without a barcode are picked from a list, and an invoice photo can add many lines at once.
- **Out:** every order takes its recipe amounts off automatically (`order_constituents`). Cancelled orders don't count, and cancelling puts the ingredients back.
- **On hand** = everything received, counted or corrected − everything used by orders since stock tracking started.
- Recipe units are converted to stock units (oz ↔ lb, fl oz ↔ ml…). If an item can't be converted (lettuce used in oz, bought by the head), the admin page asks how many recipe units are in one stock unit.
- **Reorder:** an item is flagged when what's left covers less than the supplier lead time + 2 days (from the last 14 days of orders), or when it drops below a reorder level you set.
- Scanning the same invoice twice (it has a number) or retrying a scan never counts twice.

## Keys

No key is in this repo. The Supabase URL and publishable key in `assets/core.js` are safe to be public: on their own they can only call the three functions below.

| Key | Starts with | Used by |
|---|---|---|
| Admin | `ck_a_` | `/admin/` |
| Staff | `ck_w_` | `/staff/` devices (setup link: `…/staff/#key=<staff key>`) |
| Read | `ck_r_` | teammates and other apps |

Add a key in the Supabase SQL Editor: make one with `select 'ck_r_' || encode(extensions.gen_random_bytes(16), 'hex');`, then `select cafe.add_key('<the key>', 'Name', 'read');` (`write` or `admin` for the others). Switch a key off in Table Editor → `cafe` → `api_keys` → `active`.

## API

Base: `https://dnvfeihwxhxcoroicblr.supabase.co/rest/v1/rpc/`, with `apikey=<publishable key>`.

| Function | Key | What |
|---|---|---|
| `cafe_stock` (GET) | read | On hand, used, received, days left and status for every item: `…/cafe_stock?apikey=…&key=ck_r_…&date_from=2026-11-01` |
| `cafe_orders`, `cafe_order`, `cafe_usage`, `cafe_menu` (GET) | read | Orders, one order, ingredients used, menu. `cafe_orders?after=<nextAfter>` returns only new or changed orders, so nothing is counted twice |
| `cafe_api` (POST `{"payload": {"key": …, "action": …}}`) | read / staff / admin | Everything the staff and admin pages do: `createOrder`, `updateStatus`, `barcode`, `receive`, `inventory`, `count`, `adjust`, `setMaterial`, `moves`, `barcodes`, `setMenuItem`, `setSettings` |
| `cafe_public` (POST) | none | Customers: `menu`, `placeOrder`, `status` |

## Database

Supabase → SQL Editor, run in order (safe to run again):

1. `supabase/01_orders.sql`: menu, recipes, materials, orders and the order API (schema `cafe`)
2. `supabase/02_inventory.sql`: stock, barcodes, online orders, admin

The menu, recipes, materials and keys are loaded from a private seed file that isn't in this repo.

## Files

```
index.html          customer site
staff/index.html    staff app
admin/index.html    admin panel
assets/app.css      shared look (light and dark)
assets/core.js      Supabase calls, helpers, receipt/invoice reader (Tesseract, loaded only when used)
assets/scan.js      barcode reader (phone's own reader, ZXing WebAssembly, ZXing JS, Quagga2)
assets/lib/         bundled barcode reader files
supabase/           database setup
```
