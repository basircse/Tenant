# TMS embedded server: API contract, operations and tenant portal

Scope: expenses, maintenance, notifications, reports (JSON, XLSX, PDF), audit log, tenant portal
(`/api/me/...`), file storage and downloads, push (to be replaced by polling), app releases, and the
nightly jobs.

Source of truth: Spring Boot backend `server/backend/src/main/java/com/revesoft/tms/` (packages
`expense`, `maintenance`, `notification`, `report`, `audit`, `storage`, `portal`, `jobs`, `push`,
`release`, `common`, `security`), plus the services they call (`rent.RentService`,
`agreement.AgreementService`, `payment.PaymentService`, `tenant.TenantService`). This document is
written so the Dart server can be implemented without reading the Java code. Where the Java behaviour
looks like a bug or conflicts with what the Flutter apps send, it is marked **NOTE**.

---

## 0. Cross-cutting conventions

### 0.1 Authentication and roles

* Every `/api/**` path needs `Authorization: Bearer <access token>` except `/api/auth/login`,
  `/api/auth/refresh`, `/api/auth/logout`, `/api/auth/signup`, `/api/auth/forgot-password` and
  `GET /api/app/releases/{app}`.
* Access token (HS256 JWT) claims: `sub` = user id (UUID), `org` = organisation id, `role` =
  `VENDOR|ADMIN|MANAGER|TENANT`, `name` = display name, `tid` = tenant id (tenant users only),
  `dev` = device id (optional). "Caller name" below always means the `name` claim.
* Missing/invalid/expired token: **401**, empty body, header `WWW-Authenticate: Bearer ...`.
* Role refused by a controller-level role rule (`@PreAuthorize`): **403**, empty body (no problem JSON).
  The apps fall back to their own text for 401/403 without a body.
* Staff = ADMIN or MANAGER. Service-level checks (`requireStaff`) throw 403
  `"Only administrators and managers can do this"` (normally unreachable because the controller rule
  already refused).
* A blocked/locked user and the licence (`LicenseFilter`) are checked before the endpoint runs. The
  licence check is being dropped; for reference it skipped `/api/auth/`, `/api/app/`, `/api/license`,
  `/api/vendor/`, `/api/push/` and refused other calls with a problem JSON carrying codes such as
  `LICENSE_EXPIRED`/read-only for writes. The Dart server can omit it.

Order of evaluation for one request (matters for which error wins):
1. 401 (token) → 2. account/licence filters → 3. multipart size limit (413) and request body parsing /
bean validation (400) → 4. controller role rule (403, empty) → 5. service rules (404/403/400/409...).

### 0.2 Manager property scope (`user_properties`)

`propertyScope()` of the caller:
* ADMIN → `null` = everything in the organisation.
* MANAGER → the set of `property_id` from `user_properties WHERE user_id = <caller sub>` (read from the
  database on every call, not from the token). User row missing → empty set.
* anyone else → empty set.

`inScope(scope, propertyId)` = `scope == null || (propertyId != null && scope.contains(propertyId))`.
So records with a null property (general expenses) are visible to admins only.

`checkProperty(propertyId)`: if scope is not null and does not contain the id → **403**
`"You are not assigned to this property"`.

### 0.3 Organisation isolation

All tables carry `org_id`; every query is implicitly `AND org_id = <token org>`. A record of another
organisation is treated as not existing (404 `"<What> not found"`). On a single-organisation phone
server this is trivially satisfied, but keep the column/filter if multi-org data can exist.

### 0.4 Error body (RFC 9457 problem JSON)

`Content-Type: application/problem+json`

```json
{"type":"about:blank","title":"Bad Request","status":400,"detail":"<message>","instance":"/api/expenses","code":"FILE_TYPE"}
```

* `title` = HTTP reason phrase (`Bad Request`, `Forbidden`, `Not Found`, `Conflict`,
  `Payload Too Large`). `instance` = request path. `code` only when the error has one.
* The apps read only `code`, `detail` (falling back to `title`/`message`) and `errors`.

Generic mappings (from `ApiExceptionHandler`):

| Situation | Status | detail | extra |
|---|---|---|---|
| Business rule (`BusinessException`) | given (default 400) | the message | `code` if set |
| Bean validation failed on a JSON body | 400 | `Validation failed` | `errors`: object `{fieldName: message}` (first message per field, fields in declaration order) |
| Unparseable JSON, wrong JSON type, unknown enum constant, bad UUID/date/int in path or query | 400 | `Malformed request` | — |
| Multipart over 10 MB (Spring limit) | 413 | `The file is too large (maximum 10 MB)` | `code: FILE_TOO_LARGE` |
| Missing multipart part `file` / not multipart | 400 | `Send the file as multipart/form-data field "file"` | — |
| Optimistic lock (version clash) | 409 | `The record was changed by someone else. Reload and try again.` | — |
| DB constraint violation (incl. too-long strings for VARCHAR columns) | 409 | `The change conflicts with existing data` | — |
| `BusinessException.notFound(X)` | 404 | `X not found` | — |
| Unhandled exception | 500 | Spring Boot default error JSON | — |

Bean-validation default English messages used below: `@NotBlank` → `must not be blank`; `@NotNull` →
`must not be null`; `@Size(max=N)` → `size must be between 0 and N`; `@DecimalMin` here always has the
custom message `must be greater than zero`.

JSON input rules (Jackson defaults in Spring Boot): unknown fields are ignored; enum values are
case-sensitive upper-case names (anything else → 400 `Malformed request`); `LocalDate` = `"yyyy-MM-dd"`.

### 0.5 JSON output rules

* `spring.jackson.default-property-inclusion: non_null` → any null property is **omitted**, and that
  also applies to `null` values inside maps (report rows/totals). Booleans and primitive numbers
  (`int`, `long`, `boolean`) are always present.
* UUID → string. `LocalDate` → `"2026-12-16"`. `Instant` → ISO-8601 UTC string, e.g.
  `"2026-12-16T08:30:12.345678Z"` (fraction 0/3/6 digits, as `Instant.toString`; the DB keeps
  microseconds). Clients parse with `DateTime.parse`.
* Money (`BigDecimal`, scale 2) → JSON number, e.g. `1500.00`. The apps read it as `num`, so `1500.0`
  or `1500` are equally acceptable from Dart. Always round half-up to 2 decimals before storing.
* Enums → their name string (`"IN_PROGRESS"`).

### 0.6 Business clock

`tms.zone` (default `Asia/Dhaka`). "Today" = current date in that zone. Instants are stored UTC.

### 0.7 Human-readable codes (`code_counters`)

`next(prefix, start, pad)`: per (org, prefix) atomic counter. First call stores `start` and returns it,
later calls return previous + 1. Result = `prefix + "-" + digits` left-padded with `0` to `pad` digits
(no padding when pad = 0). Used here:
* Maintenance: `next("MR")` = start 1001, pad 0 → `MR-1001`, `MR-1002`, ...
* Rent invoices (nightly job): `next("INV", 1, 0)` → `INV-1`, `INV-2`, ...
* (Receipts `RCPT-000001` use start 1, pad 6 — payment module.)

### 0.8 Audit log helper

`audit(action, entityType, entityId, details)` inserts into `audit_logs` in the same transaction with
`user_id` = caller `sub` and `user_name` = caller `name`; in jobs (no caller) `user_id = NULL`,
`user_name = "System"`.

### 0.9 Notification helpers (used everywhere)

`notifyUser(userId, title, body, dedupKey)`:
* if `dedupKey != null` and a row exists with the same `(user_id, dedup_key)` → do nothing;
* else insert `notifications(user_id, title, body, dedup_key, is_read = false)`.
* (Java then queued an FCM push after commit; replaced by polling — nothing to do.)

`notifyStaff(propertyId, title, body, dedupKey)`: for every user with `role IN (ADMIN, MANAGER)` and
`status = ACTIVE` in the org: send if role is ADMIN, or `propertyId == null`, or the manager has
`propertyId` in `user_properties`.

`notifyAdmins(title, body, dedupKey)`: every ACTIVE ADMIN.

`notifyTenant(tenantId, title, body, dedupKey)`: the (single) user with `users.tenant_id = tenantId`,
**any status**; nothing if the tenant has no login.

### 0.10 Shared formatting helpers

* `MONEY_TEXT(v, currency)` = `currency + " " + DecimalFormat("#,##0.##")` → e.g. `৳ 12,000`,
  `৳ 1,500.5` (no trailing zeros; grouping with `,`; dot decimal). Currency = `organizations.currency`
  (default `৳`).
* `DATE_DMY(d)` = `dd-MMM-yyyy` English, e.g. `05-Jan-2027`.
* `MONTH_LONG(d)` = `MMMM yyyy`, e.g. `December 2026`.
* `MONTH_SHORT(d)` = `MMM yyyy`, e.g. `Dec 2026`.
* `DAY(d)` = `d MMM yyyy`, e.g. `1 Dec 2026`.
* `STAMP(instant)` = `yyyy-MM-dd HH:mm` in business zone.
* `label(ENUM_NAME)` = lower-case, split on `_`, capitalise each word, join with space:
  `BANK_TRANSFER` → `Bank Transfer`, `PARTIALLY_PAID` → `Partially Paid`, `BKASH` → `Bkash`.

---

## 1. Expenses — `/api/expenses`

Roles: ADMIN, MANAGER (class-level). TENANT → 403 empty.

Fixed categories (not enforced on input, the field is free text):
`["Repair & Maintenance", "Utility", "Salary", "Tax", "Cleaning", "Security", "Other"]`.

### ExpenseView (response object)

| field | type | notes |
|---|---|---|
| `id` | uuid | |
| `propertyId` | uuid | absent = general expense |
| `propertyName` | string | absent when general or property missing |
| `expenseDate` | date | |
| `category` | string | |
| `amount` | number (2 dp) | |
| `description` | string | absent when null (an empty string `""` is kept and returned) |

### 1.1 `GET /api/expenses/categories`
200 → JSON array of the 7 category strings above, in that order.

### 1.2 `GET /api/expenses`
Query (all optional): `propertyId` (uuid), `category` (string, exact case-sensitive match), `from`,
`to` (dates, inclusive).

Algorithm: all expenses ordered by `expense_date DESC, created_at DESC`; keep those where
`propertyId == null ? scope == null : inScope(scope, propertyId)` (i.e. general ones only for admins,
managers only their properties); then apply the filters (`propertyId` equality — a `propertyId`
filter excludes general expenses; `category` equality; `expense_date >= from`; `<= to`).

200 →
```json
{"total": 4500.00, "items": [ExpenseView, ...]}
```
`total` = sum of `amount` of the returned items, 2 dp. No paging. App reads `items` only.

### 1.3 `POST /api/expenses` → 201 ExpenseView
Request:

| field | type | rules |
|---|---|---|
| `propertyId` | uuid or null | null/absent = general expense |
| `expenseDate` | date or null | null → today |
| `category` | string | `@NotBlank` → `must not be blank`; stored trimmed; max 50 (DB) |
| `amount` | number | `@NotNull` → `must not be null`; `>= 0.01` → `must be greater than zero`; stored rounded half-up to 2 dp |
| `description` | string or null | stored as sent (not trimmed) |

The admin app sends all five keys (`propertyId` may be null, `description` may be `""`).

Rules, in order:
1. If `propertyId` given and not found → 404 `Property not found`.
2. Scope: `propertyId == null` and caller not ADMIN → 403 `Only administrators manage general expenses`;
   `propertyId != null` → `checkProperty` (403 `You are not assigned to this property`).
3. Insert. Audit: `("Created Expense", "Expense", <id>, "<category> <amount with 2dp>")`, e.g.
   `Utility 1500.00`.

### 1.4 `PUT /api/expenses/{id}` → 200 ExpenseView
Same body/validation as create. Steps: load expense (404 `Expense not found`); check scope of the
**existing** row (same rule as step 2 above); then apply the new body (steps 1–2 for the new
`propertyId`), update all fields (`expenseDate` null → today). Audit `("Updated Expense", "Expense",
<id>, "<category> <amount>")`.

### 1.5 `DELETE /api/expenses/{id}` → 204 (no body)
Load + scope check as in update; delete (hard). Audit `("Deleted Expense", "Expense", <id>,
"<category> <amount>")`.

---

## 2. Maintenance — `/api/maintenance` (staff) and `/api/me/maintenance` (tenant)

Enums:
* `type`: `ELECTRICAL, PLUMBING, GAS, LIFT, AC, WATER, GENERAL`
* `priority` (ordered): `LOW, MEDIUM, HIGH, URGENT`
* `status` (ordered): `OPEN, ASSIGNED, IN_PROGRESS, COMPLETED, CLOSED`. "Pending" = not COMPLETED and
  not CLOSED.

### RequestView

| field | type | notes |
|---|---|---|
| `id` | uuid | |
| `code` | string | `MR-1001` |
| `tenantId` | uuid | |
| `tenantName` | string | omitted if tenant row missing |
| `unitId` | uuid | |
| `unitNo` | string | `units.unit_no` |
| `propertyId` | uuid | |
| `propertyName` | string | |
| `title` | string | |
| `type` | enum | |
| `description` | string | |
| `priority` | enum | |
| `attachment` | string | free-text link sent at creation; omitted when null (admin app sends `""`, which is stored and returned) |
| `hasAttachment` | boolean | always present; `attachment_key IS NOT NULL` |
| `attachmentType` | string | stored content type of the uploaded file, e.g. `image/jpeg` |
| `assignedTo` | string | |
| `status` | enum | |
| `createdAt` | instant | |
| `history` | array of HistoryView | **only in single-request responses** (get, create, assign, status, attach); absent in lists |

HistoryView: `{"status": enum, "changedBy": string, "note": string (omitted if null), "at": instant}`,
ordered by `created_at ASC`.

Apps read: id, code, tenantId, unitId, propertyId, tenantName, unitNo, propertyName, title, type,
description, priority, attachment, hasAttachment, assignedTo, status, history[status, at, changedBy,
note], createdAt.

### 2.1 `GET /api/maintenance` (ADMIN, MANAGER)
Query: `status` (enum, optional), `priority` (enum, optional), `propertyId` (uuid, optional),
`pendingOnly` (boolean, default `false`), `q` (string, optional). Invalid enum → 400 `Malformed request`.

Algorithm: all requests; keep `inScope(scope, propertyId)`; if `pendingOnly` keep pending; filter
status/priority/propertyId equality; build views; if `q` (trimmed, lower-cased) non-empty keep rows
where any of `code`, `title`, `tenantName`, `unitNo` contains it case-insensitively. Sort by
`priority` **descending** (URGENT first), then `createdAt` descending.

200 → `[RequestView, ...]` (no `history`). No paging.

### 2.2 `GET /api/maintenance/{id}` (ADMIN, MANAGER)
Load: not found → 404 `Request not found`; `checkProperty(propertyId)` → 403. 200 → RequestView with
`history`.

### 2.3 `POST /api/maintenance` (ADMIN, MANAGER) → 201 RequestView (with history)
Body (`CreateRequest`):

| field | type | rules |
|---|---|---|
| `tenantId` | uuid | required for staff (checked in service, see below); ignored for tenants |
| `title` | string | `@NotBlank`, `@Size(max=200)`; stored trimmed |
| `type` | enum | `@NotNull` |
| `priority` | enum | `@NotNull` |
| `description` | string | `@NotBlank`; stored trimmed |
| `attachment` | string or null | stored verbatim |

Service steps (shared with the tenant endpoint 2.9):
1. If caller is TENANT → `tenantId = token tid`. Else (staff): `tenantId` null → 400 `Select the tenant`.
2. Find the tenant's current agreement (status ACTIVE or EXPIRING). None → 400
   `Maintenance requests need an active rental agreement`. (A non-existent tenant id also lands here.)
3. Staff only: `checkProperty(agreement.propertyId)` → 403.
4. Insert request: `code = next("MR")`, tenant/unit/property from the agreement, status `OPEN`.
5. Insert history `(status OPEN, changed_by = caller name, note NULL)`.
6. Audit `("Created Maintenance Request", "Maintenance", <code>, <title>)`.
7. `notifyStaff(propertyId, "New maintenance request", "<code>: <title> (<priority lower-case>)", null)`,
   e.g. `MR-1003: Leaking tap (high)`.

### 2.4 `POST /api/maintenance/{id}/assign` (ADMIN, MANAGER) → 200 RequestView (with history)
Body: `{"assignedTo": string}` — `@NotBlank`, `@Size(max=150)`.
1. Load + scope (404 / 403).
2. Status CLOSED → 400 `Request is closed`.
3. `assigned_to = trimmed value`.
4. If status was OPEN → status change to ASSIGNED with note `Assigned to <name>` (see *status change*
   below). Otherwise no status change, no history row, no notification.
5. Audit `("Updated Maintenance Request", "Maintenance", <code>, "Assigned: <name>")`.

### 2.5 `POST /api/maintenance/{id}/status` (ADMIN, MANAGER) → 200 RequestView (with history)
Body: `{"status": enum (@NotNull), "note": string|null}`.
1. Load + scope.
2. New status ordinal `<=` current ordinal → 400 `Status can only move forward` (skipping forward is
   allowed, e.g. ASSIGNED → COMPLETED; nothing is possible from CLOSED).
3. New status is ASSIGNED or later (always true after step 2) and `assigned_to` null/blank → 400
   `Assign the request to someone first`.
4. Status change with the given note.
5. Audit `("Updated Maintenance Request", "Maintenance", <code>, "Status: <STATUS_NAME>")`.

*Status change* (internal): set status; insert history `(status, changed_by = caller name, note =
trimmed note or NULL if blank)`; `notifyTenant(tenantId, "Maintenance update",
"<code> \"<title>\" is now <status lower-case with _ → space>.", null)`, e.g.
`MR-1003 "Leaking tap" is now in progress.`

The admin app calls `/assign` then `/status` (status only if changed), sending `note` possibly `""`.

### 2.6 `POST /api/maintenance/{id}/attachment` (ADMIN, MANAGER) — multipart
Multipart field `file`. One file per request: replaces any earlier one.
1. Load + scope.
2. Status CLOSED → 400 `Request is closed`.
3. Validate & store the file (§9). Old file (if any) deleted after commit.
4. Set `attachment_key/type/size/name`.
5. Audit `("Updated Maintenance Request", "Maintenance", <code>, "Attachment uploaded")`.
200 → RequestView with history. No notification.

### 2.7 `GET /api/maintenance/{id}/attachment` (ADMIN, MANAGER)
Load + scope. No attachment → 404 `Attachment not found`. File missing on disk → 404 `File not found`.
200 → file bytes, download headers per §9.4 with fallback base name = request `code`
(e.g. `MR-1003.jpg`).

### 2.8 Tenant: `GET /api/me/maintenance`, `GET /api/me/maintenance/{id}`
TENANT only. Caller tenant = token `tid`; missing → 403 `Your login is not linked to a tenant record`.
* List: the tenant's requests ordered `created_at DESC`, RequestView **without** history, no filtering,
  no special sort.
* Single: not found or not the caller's → 404 `Request not found`. 200 RequestView **with** history.

### 2.9 Tenant: `POST /api/me/maintenance` → 201 RequestView (with history)
Same body + validation as 2.3; `tenantId` in the body (the tenant app sends it) is ignored. Runs the
`tid` check (403) then the shared create steps (no scope check for tenants). History `changed_by` =
tenant's name claim.

### 2.10 Tenant: `POST /api/me/maintenance/{id}/attachment` (multipart `file`)
Own request check (404 `Request not found`); CLOSED → 400 `Request is closed`; store as 2.6 (same audit
entry, written with the tenant as user). 200 → RequestView with history. The tenant app calls this
right after creating a request when a photo was picked.

### 2.11 Tenant: `GET /api/me/maintenance/{id}/attachment`
Own request check; same download behaviour as 2.7.

---

## 3. Notifications — `/api/notifications`

All authenticated roles (ADMIN, MANAGER, TENANT, VENDOR). Always the caller's own notifications
(`user_id = token sub`).

NotificationView: `{"id": uuid, "title": string, "body": string, "read": boolean, "createdAt": instant}`.

### 3.1 `GET /api/notifications`
Query: `limit` int, default 100, capped at 500. **NOTE**: `limit <= 0` throws in Java (500); clamp to
`>= 1` in Dart.
200 →
```json
{"unread": 3, "items": [NotificationView, ...]}
```
`items` ordered `created_at DESC`, first `limit`. `unread` = count of all the caller's rows with
`is_read = false` (not limited). Both apps poll this every 2 minutes (this replaces push).

### 3.2 `POST /api/notifications/{id}/read` → 204
Not found, or belongs to another user → 404 `Notification not found`. Sets `is_read = true` (idempotent).
No body required (apps send `{}`).

### 3.3 `POST /api/notifications/read-all` → 204
`UPDATE notifications SET is_read = 1 WHERE user_id = :me AND is_read = 0`.

There is no delete endpoint and no "unread count" endpoint other than the `unread` field.

### 3.4 Notifications created by the features in this document

| Trigger | Recipients | title | body | dedup key |
|---|---|---|---|---|
| Maintenance created | staff of property | `New maintenance request` | `<code>: <title> (<priority lower>)` | — |
| Maintenance status change (incl. auto-ASSIGNED on assign) | tenant | `Maintenance update` | `<code> "<title>" is now <status lower, _→space>.` | — |
| Job: agreement expired | staff of property | `Agreement expired` | `<agCode> (<tenantName>, <unitNo>) expired on <DATE_DMY end>.` | `expired:<agreementId>` |
| Job: agreement expired | tenant | `Agreement expired` | `Your agreement <agCode> expired on <DATE_DMY end>.` | `expired:<agreementId>` |
| Job: agreement expiring | staff of property | `Agreement expiring soon` | `<agCode> (<tenantName>, <unitNo>) ends on <DATE_DMY end>.` | `expiring:<agreementId>` |
| Job: agreement expiring | tenant | `Agreement expiring soon` | `Your agreement <agCode> ends on <DATE_DMY end>. Contact management to renew.` | `expiring:<agreementId>` |
| Job: invoice generated | tenant | `Rent generated` | `Rent for <MONTH_LONG>: <MONEY_TEXT total>, due <DATE_DMY due>.` | — |
| Job: invoice overdue | tenant | `Payment overdue` | `Rent for <MONTH_LONG> (<MONEY_TEXT due>) was due on <DATE_DMY due>.` | `overdue:<invoiceId>` |
| Job: invoice overdue | staff of property | `Overdue rent` | `Invoice <invCode> (<tenantName>, unit <unitNo>): <MONEY_TEXT due> for <MONTH_LONG> is overdue.` | `overdue:<invoiceId>` |
| Job: invoice due within 3 days | tenant | `Rent due` | `Rent for <MONTH_LONG> (<MONEY_TEXT due>) is due on <DATE_DMY due>.` | `due:<invoiceId>` |
| Job: invoice due within 3 days | staff of property | `Rent due soon` | `Invoice <invCode> (<tenantName>, unit <unitNo>): <MONEY_TEXT due> for <MONTH_LONG> is due on <DATE_DMY due>.` | `due:<invoiceId>` |

In the agreement messages a missing tenant/unit is written as `-`. In the invoice messages a missing
name is written as `null` (Java string concatenation). Other modules (agreements, payments, users,
licence) create further notifications — see their specs.

---

## 4. Reports — `/api/reports`

Roles: ADMIN, MANAGER. Managers are limited to assigned properties (same scope rules as the list
screens). Everything is computed on the fly; nothing is stored.

### 4.1 `GET /api/reports` → list of report types
200 → array, in this order:
```json
[
 {"type":"rent-roll","title":"Rent Roll","usesPeriod":false},
 {"type":"collections","title":"Collections","usesPeriod":true},
 {"type":"dues","title":"Outstanding Dues","usesPeriod":false},
 {"type":"expenses","title":"Expenses","usesPeriod":true},
 {"type":"profit-loss","title":"Profit & Loss","usesPeriod":true},
 {"type":"occupancy","title":"Occupancy","usesPeriod":false},
 {"type":"tenants","title":"Tenants","usesPeriod":false}
]
```

### 4.2 `GET /api/reports/{type}`
Query:

| param | type | default | notes |
|---|---|---|---|
| `format` | string | `json` | case-insensitive `json`, `xlsx`, `pdf`; else 400 `format must be json, xlsx or pdf` (checked first) |
| `from` | date | — | period reports only |
| `to` | date | — | period reports only |
| `month` | `yyyy-MM` | — | period reports: overrides from/to; `dues`: filters billing month |
| `propertyId` | uuid | — | not found → 404 `Property not found`; not assigned → 403 `You are not assigned to this property` |

`{type}` matched case-insensitively against the slugs; unknown → 404, `code: "REPORT_TYPE"`,
detail `Unknown report "<type>"`. Bad date/month/uuid → 400 `Malformed request`.
The admin app sends `from`, `to` (for period reports) and `propertyId`.

**Period** (computed from `today` in business zone):
* Snapshot reports (`usesPeriod=false`): no date filter. `text` = `As of <DAY(today)>` plus
  ` · <MONTH_SHORT(month)>` if `month` given. `label` = `month` (`2026-12`) if given, else today
  (`2026-12-16`). from/to are ignored.
* Period reports, `month` given: from = 1st, to = last day of month; label `2026-12`; text `Dec 2026`.
* Period reports, no month/from/to: current month as above.
* Period reports, from and/or to given: both given and `to < from` → 400 `'to' must not be before 'from'`.
  Filter uses exactly the given bounds (an absent bound = unbounded). label =
  `<from or "start">_<to or today>` (ISO dates); text = (`from` absent ? `Up to ` : `<DAY(from)> - `)
  + `<DAY(to or today)>`.

`subtitle` = period text + (propertyId given ? ` · <property name>` : ``). The separator is
` · ` (U+00B7 middle dot with spaces).

**JSON response (`format=json`)**, 200 `application/json` — a ReportTable:
```json
{
  "title": "Collections",
  "subtitle": "Dec 2026 · Green View",
  "columns": [{"key":"date","label":"Date","type":"date"}, ...],
  "rows": [{"date":"2026-12-02","receiptNo":"RCPT-000012", ...}, ...],
  "totals": {"date":"Total (5 payments)","amount":60000.00},
  "summary": [{"label":"Cash","value":20000.00,"type":"money"}, ...]
}
```
* column `type`: `text | money | date | number | percent`. Text values are strings, money/number/percent
  are JSON numbers (percent is 0–100, one decimal), dates are ISO strings.
* rows/totals are objects keyed by column `key`; null cells are omitted.
* `totals` always present for every report below. `summary` omitted when there are no items.
* The app reads `title`, `subtitle`, `columns[key,label,type]`, `rows`, `totals`, `summary[label,value,type]`.

**Downloads**: `format=xlsx` → `Content-Type: application/vnd.openxmlformats-officedocument.spreadsheetml.sheet`,
`format=pdf` → `application/pdf`; both with `Content-Length` and
`Content-Disposition: attachment; filename="<slug>-<label>.<ext>"`, e.g. `collections-2026-12.xlsx`,
`rent-roll-2026-12-16.pdf`, `expenses-2026-12-01_2026-12-16.pdf`, `collections-start_2026-12-16.xlsx`.
The slug is the canonical lower-case slug. Both render the same table (layouts in §4.4, §4.5) with
`orgName` = `organizations.name` and `generatedAt` = `STAMP(now)`.

### 4.3 Report definitions

Common: `units.status ∈ {AVAILABLE, OCCUPIED, RESERVED, MAINTENANCE, INACTIVE}`; "current agreement" =
status ACTIVE or EXPIRING; "open invoice" = status PENDING, PARTIALLY_PAID or OVERDUE;
`invoice.total = rent + service + utility + other`; `invoice.due = CANCELLED ? 0 : max(0, total − paid)`;
`daysOverdue = (open && today > dueDate) ? days(today − dueDate) : 0`;
`agreement.totalMonthly`/`unit.totalMonthly` = monthly_rent + service_charge + utility_charge + other_charge.
String sorts below are Java `String.compareTo` (case-sensitive, code-unit order) unless noted.

#### rent-roll (snapshot; month ignored)
Columns: `property` Property text · `unit` Unit text · `floor` Floor text · `status` Status text ·
`tenant` Tenant text · `agreementEnd` Agreement Ends date · `monthlyRent` Monthly Rent money ·
`outstanding` Outstanding money.

Rows: every unit in scope (and `= propertyId` if given) with status ≠ INACTIVE, sorted by property name
(missing property → `""`), then `floor`, then `unit_no`. Per unit: current agreement for the unit
(first found); tenant of that agreement.
* property = property name; unit = unit_no; floor = floor; status = `label(unit.status)`;
* tenant = tenant name (omitted if no current agreement);
* agreementEnd = agreement end_date (omitted if none);
* monthlyRent = agreement ? agreement.totalMonthly : unit.totalMonthly;
* outstanding = sum of `due` over open invoices of that unit (2 dp).

Totals: `property` = `Total (<n> units)`, `monthlyRent` = Σ monthlyRent, `outstanding` = Σ outstanding.
Summary: `Occupied units` (number) = count of rows whose unit status is OCCUPIED; `Other units` (number)
= n − occupied.

#### collections (period)
Data: payments with `voided = false`, in scope, `payment_date` within period, `property_id = propertyId`
if given. Sorted by payment_date ASC, then receipt_no ASC.
Columns: `date` Date date · `receiptNo` Receipt No text · `tenant` Tenant text · `property` Property
text · `unit` Unit text · `month` Rent Month text · `method` Method text · `reference` Reference text ·
`amount` Amount money.
Row: payment_date, receipt_no, tenant name, property name, unit_no, `MONTH_SHORT(invoice.billing_month)`
(omitted if invoice missing), `label(method)`, reference_no, amount.
Totals: `date` = `Total (<n> payments)`, `amount` = Σ.
Summary: one money item per payment method present, in enum order `CASH, BANK_TRANSFER, BKASH, NAGAD,
OTHER`, label `label(method)` (`Cash`, `Bank Transfer`, `Bkash`, `Nagad`, `Other`), value Σ amount.

#### dues (snapshot; `month` filters billing month)
Data: open invoices with due > 0, in scope, property filter, `billing_month = month-01` if month given.
Sorted by daysOverdue DESC, then due DESC.
Columns: `invoice` Invoice text · `tenant` Tenant text · `property` Property text · `unit` Unit text ·
`month` Rent Month text · `dueDate` Due Date date · `total` Billed money · `paid` Paid money · `due` Due
money · `daysOverdue` Days Overdue number · `status` Status text.
Row: code, tenant name, property name, unit_no, `MONTH_SHORT(billing_month)`, due_date, total,
paid_amount, due, daysOverdue (integer), `label(status)`.
Totals: `invoice` = `Total (<n> invoices)`, `total`, `paid`, `due` = sums.
Summary: `Overdue invoices` (number) = count with daysOverdue > 0; `Overdue amount` (money) = Σ due of
those.

#### expenses (period)
Data: same as `GET /api/expenses` with `propertyId`, `from`, `to` (general expenses only for admins and
only without property filter), then stable-sorted by expense_date ASC (ties keep created_at DESC order).
Columns: `date` Date date · `category` Category text · `property` Property text · `description`
Description text · `amount` Amount money.
Row: expense_date, category, property name or `General` when property_id is null, description, amount.
Totals: `date` = `Total (<n> expenses)`, `amount` = Σ.
Summary: one money item per category, sorted by category string ascending, value Σ amount.

#### profit-loss (period)
* collected[property] = Σ amount of collections data (as in the collections report) grouped by property.
* spent[property] = Σ of expenses data (as in the expenses report) with a property; `general` = Σ of
  those without property.
Columns: `property` Property text · `collected` Rent Collected money · `expenses` Expenses money ·
`net` Net money · `margin` Margin percent.
Rows: every property ordered by name ASC (DB collation, case-insensitive), skipping out-of-scope ones and
others than `propertyId` if given (properties with no activity are included with zeros):
`[name, in, out, in − out, margin(in, out)]`.
If `general > 0`: extra row `["General (all properties)", 0.00, general, −general, (omitted)]`.
`margin(in,out)` = in ≤ 0 ? null (omitted) : round_half_up((in − out) × 100 / in, 1 decimal).
Totals: `property` = `Total`, `collected` = Σin, `expenses` = Σout (incl. general), `net` = Σin − Σout,
`margin` = margin(Σin, Σout) (omitted if null). No summary.

#### occupancy (snapshot)
Units with status ≠ INACTIVE grouped by property.
Columns: `property` Property text · `units` Units number · `occupied` Occupied number · `vacant` Vacant
number · `other` Reserved / Maintenance number · `occupancy` Occupancy percent.
Rows: every in-scope property (filtered by `propertyId`) ordered by name: `[name, n, #OCCUPIED,
#AVAILABLE, n − occ − vac, percent(occ, n)]`; `percent(p, w)` = w = 0 ? 0.0 : round_half_up(p×100/w, 1).
Totals: `property` = `Total`, `units`, `occupied`, `vacant`, `other` = sums, `occupancy` = percent of
sums. No summary.

#### tenants (snapshot)
Data = tenant list: all tenants ordered by name ASC; managers see a tenant if the tenant has no
agreements at all or any agreement (any status) on an assigned property; `propertyId` keeps only tenants
whose current agreement's property = propertyId.
Columns: `code` Code text · `name` Name text · `phone` Phone text · `property` Property text · `unit`
Unit text · `status` Status text · `monthlyRent` Monthly Rent money · `outstanding` Outstanding money.
Row: code, name, mobile, current agreement property name, unit_no, `label(tenant.status)`
(`Active`/`Inactive`/`Previous`), current agreement totalMonthly (omitted if none), outstanding (Σ due of
the tenant's open invoices, 2 dp).
Totals: `code` = `Total (<n> tenants)`, `monthlyRent` = Σ (tenants with a current agreement),
`outstanding` = Σ. No summary.

### 4.4 XLSX layout (`excel` package)

One sheet named after the report title (≤ 31 chars; `Profit & Loss` etc. are valid). Rows are 0-based:

| row | content | style |
|---|---|---|
| 0 | A: title | bold, 14 pt |
| 1 | A: subtitle | plain |
| 2 | A: `<orgName> · Generated <generatedAt>` | italic, grey (50%) |
| 3 | empty | |
| 4 | header: column labels in A, B, ... | bold, solid fill grey 25% (`#C0C0C0`), thin bottom border |
| 5.. | one row per data row | see cell formats |
| next | totals row (if totals) | bold + thin top border on every cell of the row |
| +1 | empty (only if summary) | |
| next.. | summary: A = label (bold), B = value formatted by its type (non-bold) | |

Cell formats by column type:
* money → numeric cell, format `#,##0.00`
* number → numeric, `#,##0.##`
* percent → numeric value **/100**, format `0.0%`
* date → real date cell, format `yyyy-mm-dd`; a non-date value in a date column (the
  `Total (n …)` label in collections/expenses) is written as a plain **string without any style** (not
  bold, no border).
* text → string; in the totals row bold + top border.
* null → empty cell (in the totals row it still gets bold + top border style).

Freeze panes below the header (first 5 rows frozen, no frozen columns). Column widths: auto-fit plus a
little padding, clamped to 10–60 characters (Java falls back to 18 characters when auto-size fails).

### 4.5 PDF layout (`pdf` package)

* Page: A4 portrait; **landscape when the table has more than 6 columns** (rent-roll, collections,
  dues, tenants → landscape; expenses, profit-loss, occupancy → portrait). Margins: left 30, right 30,
  top 30, bottom 40 pt.
* Fonts: Helvetica (built-in, Latin-1 only). All text passes through `safe()`: replace `৳` with `Tk`,
  `•` `–` `—` with `-`, then any char with code ≥ 256 → `?`. (`·` U+00B7 is kept.)
* Header block (flowing paragraphs):
  1. org name — Helvetica Bold 11, colour rgb(60,60,60)
  2. title — Helvetica Bold 15
  3. subtitle — Helvetica 9
  4. `Generated <generatedAt>` — Helvetica 8, grey rgb(128,128,128)
  5. empty line (9 pt)
* Table: full width, equal column widths, header row repeated on every page. Default cell borders
  (0.5 pt on all sides).
  * Header cells: column label, Helvetica Bold 9, background rgb(230,230,230), padding 4.
  * Alignment: text and date columns left; money, number, percent right (header too).
  * No rows → one cell spanning all columns: `No data for the selected filters`, Helvetica 9, padding 6.
  * Data cells: Helvetica 9, padding 3.
  * Totals row: Helvetica Bold 9, padding 3, top border width 1.2 pt.
* Summary (if any): empty line, then a 2-column table, 45 % of page width, left-aligned: label
  (Helvetica Bold 9, left) | value (Helvetica 9, aligned by type), padding 3, default borders.
* Value formatting: money `#,##0.00`; number `#,##0.##`; percent `0.0` + `%` (e.g. `75.0%`); date ISO
  `yyyy-MM-dd` (non-date values as text); text as is; null → empty. Dot decimal, comma grouping.
* Footer on every page, baseline 20 pt above the page bottom (`bottom margin − 20`), Helvetica 8 grey:
  left at left margin `<orgName> - generated <generatedAt>`; right-aligned at right margin `Page <n>`.

### 4.6 Receipt PDF (used by `/api/me/payments/{id}/receipt.pdf` and the staff receipt endpoint)

* Page A5, same margins, fonts, `safe()` and footer as 4.5 (footer org = `receipt.organization`,
  generatedAt = `STAMP(now)`).
* Body:
  1. organisation name upper-case, centered, Helvetica Bold 15
  2. `MONEY RECEIPT`, centered, Helvetica Bold 11 rgb(60,60,60)
  3. empty line
  4. 2-column table, widths 35 % / 65 %, full width, **no borders**, padding 3; label Helvetica Bold 9,
     value Helvetica 9 (`safe()`, null → ``). Lines in order:
     * `Receipt No` → receiptNo
     * `Date` → payment date ISO
     * `Tenant` → `<tenantName>` + (tenantCode non-blank ? ` (<tenantCode>)` : ``)
     * `Property / Unit` → `<propertyName> - <unitNo>` (nulls as ``)
     * `Invoice` → `<invoiceCode> (<billingMonth>)` (billingMonth is already `MMMM yyyy`)
     * `Invoice total` → `<cur> <#,##0.00 invoiceTotal>`
     * `Amount paid` → `<cur> <#,##0.00 amountPaid>`
     * `Method` → method name with `_` → space (`BANK TRANSFER`)
     * `Reference` → only if non-blank
     * `Balance after` → `<cur> <#,##0.00 balanceAfter>`
     * `Remarks` → only if non-blank
     * `Received by` → receivedBy
     where `cur` = safe(currency) (so `৳` prints `Tk`).
  5. If voided: empty line, then `VOIDED: <voidReason>` centered, Helvetica Bold 12, red.
* Response: 200 `application/pdf`, `Content-Disposition: attachment; filename="receipt-<receiptNo with
  everything except [A-Za-z0-9-] removed>.pdf"`, e.g. `receipt-RCPT-000012.pdf`.

---

## 5. Audit log — `/api/audit`

Role: ADMIN only.

### `GET /api/audit`
Query: `entityType` (string, exact match; blank = any), `q` (string; blank = none), `limit` (int,
default 200, clamped to 1..1000). The admin app sends `limit=500`.

Filter: `q` → `%<trimmed lower-case q>%` matched with SQL `LIKE` (so `%`/`_` in q are wildcards)
against `lower(action)`, `lower(user_name)`, `lower(entity_id)`, `lower(details)` (any). Ordered
`created_at DESC`, first `limit` rows.

200 → array of
```json
{"id": uuid, "at": instant (created_at), "userName": string, "action": string,
 "entityType": string?, "entityId": string?, "details": string?}
```

Audit entries written by features in this document:

| action | entityType | entityId | details |
|---|---|---|---|
| `Created Expense` / `Updated Expense` / `Deleted Expense` | `Expense` | expense uuid | `<category> <amount 2dp>` |
| `Created Maintenance Request` | `Maintenance` | MR code | title |
| `Updated Maintenance Request` | `Maintenance` | MR code | `Assigned: <name>` / `Status: <STATUS>` / `Attachment uploaded` |
| `Agreement Expired` (job) | `Agreement` | agreement code | (null) |
| `Generated Rent` (job, only if ≥1 created) | `Rent` | `yyyy-MM` | `<n> invoice(s) (automatic)` |

---

## 6. Tenant portal — `/api/me/...`

Role: TENANT only (others → 403 empty). Every endpoint first resolves `tenantId = token tid`; if
absent → 403 `Your login is not linked to a tenant record` (for `POST /api/me/maintenance` the body is
validated first). Records not belonging to this tenant → 404 `<What> not found`. No property scope.

Endpoints actually called by the tenant app: `home`, `agreements`, `invoices`, `payments`,
`maintenance` (list/create/attachment upload/download), `documents` (list + file),
`payments/{id}/receipt`, `payments/{id}/receipt.pdf`. `profile` and `maintenance/{id}` exist but are
not used.

### 6.1 Shared view objects

**TenantView**: `id`, `code`, `name`, `mobile`, `email`?, `nid`, `dateOfBirth`? (date),
`presentAddress`?, `emergencyContact`?, `occupation`?, `status` (`ACTIVE|INACTIVE|PREVIOUS`),
`createdAt` (instant), `currentUnit`? (object, absent when no current agreement), `outstanding` (money:
Σ due of the tenant's open invoices).
`currentUnit` = `{agreementId, unitId, unitNo?, propertyId, propertyName?, monthlyTotal (money,
agreement totalMonthly), endDate (date)}` of the tenant's current (ACTIVE/EXPIRING) agreement.

**AgreementView**: `id`, `code`, `tenantId`, `tenantName`?, `unitId`, `unitNo`?, `propertyId`,
`propertyName`?, `startDate`, `endDate`, `daysRemaining`? (long, `endDate − today` in days, only for
ACTIVE/EXPIRING), `monthlyRent`, `serviceCharge`, `utilityCharge`, `otherCharge`, `totalMonthly`,
`securityDeposit`, `advanceAmount` (money), `dueDay` (int, always), `documentRef`?, `terms`?, `status`
(`DRAFT|ACTIVE|EXPIRING|EXPIRED|TERMINATED`), `renewedFromId`?, `terminatedOn`? (date),
`terminationReason`?.

**InvoiceView**: `id`, `code`, `tenantId`, `tenantName`?, `agreementId`, `unitId`, `unitNo`?,
`propertyId`, `propertyName`?, `billingMonth` (date, 1st of month), `dueDate`, `rentAmount`,
`serviceCharge`, `utilityCharge`, `otherCharge`, `totalAmount`, `paidAmount`, `dueAmount` (money),
`daysOverdue` (long, always), `status` (`PENDING|PARTIALLY_PAID|PAID|OVERDUE|CANCELLED`),
`cancelReason`?.

**InvoiceList**: `{totalBilled, collected, outstanding, items: [InvoiceView]}` — the three sums are
over items whose status ≠ CANCELLED: Σ totalAmount, Σ paidAmount, Σ dueAmount (2 dp).

**PaymentView**: `id`, `code`, `receiptNo`, `invoiceId`, `invoiceCode`?, `billingMonth`? (date),
`tenantId`, `tenantName`?, `unitId`, `unitNo`?, `propertyId`, `propertyName`?, `paymentDate`,
`amount`, `method` (`CASH|BANK_TRANSFER|BKASH|NAGAD|OTHER`), `referenceNo`?, `remarks`?, `recordedBy`,
`voided` (boolean), `voidReason`?.

**PaymentList**: `{total (Σ amount of non-voided items), items: [PaymentView]}`.

**Receipt**: `organization` (org name), `receiptNo`, `date` (payment date), `tenantName`, `tenantCode`
(`""` if tenant missing), `propertyName`, `unitNo`, `invoiceCode`, `billingMonth` (string
`MMMM yyyy`, e.g. `December 2026`), `invoiceTotal`, `amountPaid`, `method` (enum), `referenceNo`?,
`balanceAfter` (= invoice due amount **now**, not at payment time), `remarks`?, `receivedBy`
(= payment recorded_by), `voided`, `voidReason`?, `currency`, `text`. The tenant app reads only
`receiptNo`, `text`, `voided`.
`text` (lines joined with `\n`, trailing `\n`):
```
<ORG NAME UPPER-CASE>
MONEY RECEIPT
------------------------------------            (36 dashes)
Receipt No : <receiptNo>
Date       : <yyyy-MM-dd>
Tenant     : <tenantName> (<tenantCode>)
Unit       : <propertyName> • <unitNo>
Invoice    : <invoiceCode> (<MONTH_LONG>)
------------------------------------
Amount Paid: <MONEY_TEXT amount>
Method     : <METHOD_ENUM_NAME>
Reference  : <referenceNo>                       (only if non-blank)
Balance    : <MONEY_TEXT invoice due>
Received by: <recordedBy>
*** VOIDED: <voidReason> ***                     (only if voided)
```

**DocumentView**: `id`, `name`, `docType`, `reference`, `addedAt` (instant = created_at), `hasFile`
(boolean, `file_key IS NOT NULL`), `contentType`?, `sizeBytes`? (long).

### 6.2 Endpoints

| Method + path | Response |
|---|---|
| `GET /api/me/home` | Home (below) |
| `GET /api/me/profile` | TenantView (tenant row missing → 404 `Tenant not found`) |
| `GET /api/me/agreements` | `[AgreementView]` — tenant's agreements except DRAFT, sorted start_date DESC |
| `GET /api/me/invoices` | InvoiceList — tenant's invoices ordered billing_month DESC (all statuses) |
| `GET /api/me/payments` | PaymentList — tenant's payments ordered payment_date DESC, created_at DESC, **including voided** |
| `GET /api/me/payments/{id}/receipt` | Receipt; not own / missing → 404 `Payment not found` |
| `GET /api/me/payments/{id}/receipt.pdf` | PDF (§4.6); same 404 |
| `GET /api/me/documents` | `[DocumentView]` — tenant's documents ordered created_at ASC |
| `GET /api/me/documents/{id}/file` | file download (§9.4, fallback base name = document `name`); not own → 404 `Document not found`; no file → 404 `File not found` |
| `GET /api/me/maintenance` | §2.8 |
| `GET /api/me/maintenance/{id}` | §2.8 |
| `POST /api/me/maintenance` | §2.9 (201) |
| `POST /api/me/maintenance/{id}/attachment` | §2.10 |
| `GET /api/me/maintenance/{id}/attachment` | §2.11 |

**Home** (`GET /api/me/home`):
```json
{
  "tenant": TenantView,
  "currentAgreement": AgreementView,      // omitted if none: first of /api/me/agreements with status ACTIVE or EXPIRING
  "outstanding": 12000.00,                // InvoiceList.outstanding of the tenant's invoices
  "nextDue": InvoiceView,                 // omitted if none: first of `unpaid`
  "unpaid": [InvoiceView],                // open invoices (PENDING/PARTIALLY_PAID/OVERDUE) sorted by dueDate ASC
  "openMaintenance": 2                    // count of the tenant's requests not COMPLETED/CLOSED
}
```
The tenant app reads `tenant`, `currentAgreement`, `outstanding`, `nextDue`, `openMaintenance`.
Tenant row missing → 404 `Tenant not found`.

All portal endpoints are read-only except the maintenance create/attachment ones.

---

## 7. Push — `/api/push` (replaced by polling)

Current Java behaviour (for reference only; neither Flutter app calls these endpoints today — both poll
`GET /api/notifications` every 2 minutes):
* `POST /api/push/token` body `{"token": string (@NotBlank, max 512), "platform": string? (max 30)}` →
  200 `{"id": uuid, "app": "ADMIN"|"TENANT", "platform"?: string}`. Upserts a row in `push_tokens`
  keyed by the globally unique token (moving it to the caller; app = TENANT for tenant users else ADMIN).
* `DELETE /api/push/token` body `{"token": string}` → 204; deletes the caller's row with that token,
  unknown tokens ignored.
* Logout also removes the given token. Every inserted notification was pushed via FCM after commit
  (title/body + data `{type:"notification", notificationId}`), skipped for orgs whose licence is not
  ACTIVE/GRACE; dead tokens deleted.

Dart server recommendation: keep both endpoints as harmless stubs (validate as above, return
`{"id": <random uuid>, "app": ..., "platform": ...}` / 204) and do not deliver pushes; the
`notifications` table + polling is the delivery mechanism. `push_tokens` table can be dropped.

---

## 8. App releases — `GET /api/app/releases/{app}` (public)

No authentication. `app` must be exactly `admin` or `tenant`; else 404 `App not found`.
200 →
```json
{"app":"tenant","latestVersion":"1.4.0","minVersion":"1.2.0","downloadUrl":"https://...","notes":"..."}
```
All four fields come from configuration (`tms.apps.<app>.latest-version|min-version|download-url|notes`,
env `ADMIN_APP_LATEST`, `ADMIN_APP_MIN`, `ADMIN_APP_URL`, `ADMIN_APP_NOTES`, `TENANT_APP_*`); blank →
omitted, else trimmed. The apps compare their installed version: below `minVersion` = forced update,
below `latestVersion` = optional update; any error = no update. On an embedded phone server this can be
served from a small settings store (or always return just `{"app": "<app>"}`).

---

## 9. File storage

### 9.1 Location and keys
Files live on disk under `<storage dir>/<org uuid>/<random uuid>` (default dir `./data/files`; prod
`/data/files`). The DB stores the key `"<org uuid>/<random uuid>"`. The client's file name is never part
of the path. A key that is not exactly two UUIDs, or whose org part is not the caller's org, behaves as
missing (404 `File not found`).

### 9.2 Upload validation (order)
Uploads are `multipart/form-data` with one part named `file` (the apps never send other fields here).
1. Request > 10 MB per file / 11 MB per request → 413 `FILE_TOO_LARGE` `The file is too large (maximum 10 MB)`
   (rejected while parsing, before any business check).
2. Part `file` missing → 400 `Send the file as multipart/form-data field "file"`.
3. Empty file → 400, `code: FILE_EMPTY`, `Choose a file to upload`.
4. Size > 10 MB (10 × 1024 × 1024 bytes) → 413, `code: FILE_TOO_LARGE`, `The file is too large (maximum 10 MB)`.
5. Type: declared part `Content-Type` normalised (part before `;`, trimmed, lower-case; `image/jpg` and
   `image/pjpeg` → `image/jpeg`) must be one of `application/pdf`, `image/jpeg`, `image/png`,
   `image/webp` **and** equal the type sniffed from the first bytes:
   * `25 50 44 46 2D` (`%PDF-`) → application/pdf
   * `FF D8 FF` → image/jpeg
   * `89 50 4E 47 0D 0A 1A 0A` → image/png
   * `52 49 46 46 ?? ?? ?? ?? 57 45 42 50` (`RIFF....WEBP`) → image/webp
   otherwise 400, `code: FILE_TYPE`, `Only PDF, JPEG, PNG or WebP files can be uploaded`.

   **NOTE (compatibility):** the Flutter `ApiClient.upload` uses `http.MultipartFile.fromBytes(...)`
   without a `contentType`, so Dart sends `Content-Type: application/octet-stream` for the part. Under
   the strict Java rule those uploads are refused with `FILE_TYPE`. For the embedded server, accept the
   upload when the declared type is missing or `application/octet-stream` and the sniffed type is one of
   the four allowed types (store the **sniffed** type). Keep refusing when a declared allowed type
   disagrees with the sniffed one, and when nothing is sniffed.
6. Store bytes; on transaction rollback the new file is deleted; the replaced file (maintenance) is
   deleted only after commit.

Stored metadata: `content_type` = validated type, `size_bytes` = byte length, `original_name` =
`cleanName(part filename)`:
* `\` → `/`, keep the text after the last `/`;
* remove control characters and `" < > | : * ? ;`; trim;
* empty, `.` or `..` → null; longer than 255 → keep the **last** 255 chars.

### 9.3 Where uploads are used
* Maintenance attachment (`maintenance_requests.attachment_key/type/size/name`) — §2.6, §2.10.
* Tenant documents (`tenant_documents.file_key/content_type/size_bytes/original_name`) — uploaded by staff
  (tenant module spec); downloaded by tenants via `/api/me/documents/{id}/file`.

### 9.4 Download response
200, body = file bytes,
* `Content-Type: <stored content type>`
* `Content-Length: <stored size>` (or actual file length if size is null)
* `Content-Disposition: attachment; filename="<name>"` for ASCII names, or
  `attachment; filename*=UTF-8''<percent-encoded UTF-8>` when the name has non-ASCII characters (RFC 5987;
  unreserved chars `A-Z a-z 0-9 ! # $ & + - . ^ _ \` | ~` kept, everything else `%XX`). The apps parse
  `filename*=UTF-8''…` first, then `filename="…"`.

`<name>` = `downloadName(originalName, baseName, contentType)`:
* `ext` = `pdf|jpg|png|webp` for the four types (else `bin`);
* `name = cleanName(originalName)`; if null → `base = baseName with every char except letters, digits,
  space, '.', '_', '-' removed, trimmed`; `name = (base empty ? "file" : base) + "." + ext`;
* else if `name` (lower-case) does not end with `.<ext>` (and not `.jpeg` when ext is `jpg`) → append
  `.<ext>`.
Generated downloads (reports, receipts) use the same header with their fixed names.

---

## 10. Nightly jobs (`DailyJobs`)

Schedule: every day at **00:15** business-zone time (cron `0 15 0 * * *`, `tms.jobs.daily-cron`), and
once at application start-up (`tms.jobs.run-on-startup`, default true). Safe to run repeatedly
(idempotent thanks to the status checks and dedup keys). On the phone server: run at start-up and
whenever the date changes / at 00:15 while the process is alive.

For each organisation (skip the vendor org and orgs whose licence is PENDING, REJECTED or SUSPENDED —
licence part may be dropped), run **in one transaction**, acting as user `System` (ADMIN role, user id
null). A failure rolls back that org only and is logged.

Steps, in order:

1. **Licence reminders** (to be dropped): notifies admins `Subscription expiring` at ≤15/7/1 days left
   (dedup `license:<expiry date>:<threshold>`), `Subscription expired` during grace/after expiry.
2. **Agreement statuses** (`AgreementService.refreshStatuses`):
   `alertLimit = today + organizations.expiry_alert_days` (default 30). For every agreement with status
   ACTIVE or EXPIRING:
   * `end_date < today` → status **EXPIRED**; then *release*: if the unit has no other ACTIVE/EXPIRING
     agreement → `units.status = AVAILABLE`; if the tenant has no other ACTIVE/EXPIRING agreement →
     `tenants.status = PREVIOUS`. Audit `("Agreement Expired", "Agreement", <code>, null)`. Notify staff
     and tenant (`Agreement expired`, dedup `expired:<id>`, texts in §3.4).
   * else `end_date <= alertLimit` → status **EXPIRING**; notify staff and tenant (`Agreement expiring
     soon`, dedup `expiring:<id>`).
   * else → status **ACTIVE** (an EXPIRING agreement whose end date moved out of the window goes back).
3. If `organizations.auto_generate_rent` (default true): **rent generation** for the current month
   (`RentService.generate(currentMonth, system=true)`), which ends by running step 4. Otherwise run
   step 4 only.
   Generation: `first` = 1st of month, `last` = last day. For every ACTIVE/EXPIRING agreement (no scope
   restriction) where `start_date <= last` and `end_date >= first` and no invoice exists for
   `(agreement_id, billing_month = first)` with status ≠ CANCELLED: insert `rent_invoices` with
   `code = next("INV", 1, 0)`, tenant/agreement/unit/property from the agreement,
   `billing_month = first`, `due_date = month day min(max(due_day,1),28)`, `rent_amount = monthly_rent`,
   `service_charge`, `utility_charge`, `other_charge` copied, `paid_amount = 0`, `status = PENDING`;
   notify tenant `Rent generated` (no dedup; text §3.4, amount = invoice total, `MONEY_TEXT` with org
   currency). If ≥1 created: audit `("Generated Rent", "Rent", "yyyy-MM", "<n> invoice(s) (automatic)")`.
4. **Invoice statuses and reminders** (`RentService.refreshStatuses`): for every invoice with status
   PENDING, PARTIALLY_PAID or OVERDUE:
   * new status: `paid >= total` → PAID; else `due_date < today` → **OVERDUE**; else `paid > 0` →
     PARTIALLY_PAID; else PENDING.
   * if the new status is not open (PAID) → next invoice.
   * `overdue` = status OVERDUE; `dueSoon` = `today <= due_date <= today + 3 days`.
   * overdue → notify tenant `Payment overdue` and staff of the property `Overdue rent`, dedup
     `overdue:<invoiceId>`;
   * else dueSoon → notify tenant `Rent due` and staff `Rent due soon`, dedup `due:<invoiceId>`.
   (texts in §3.4; amounts = current `due` with `MONEY_TEXT`.)

There is no separate "overdue marking" job; invoices only become OVERDUE in step 4 (also run after
manual rent generation and after payments in the rent/payment modules).

---

## 11. Database tables (SQLite)

Conventions for the SQLite port: UUIDs as `TEXT` (36-char lower-case), instants as `TEXT` ISO-8601 UTC
with microseconds (`2026-12-16T08:30:12.345678Z`) so lexical order = time order, dates as `TEXT`
`yyyy-MM-dd`, money as `TEXT` decimal string or `INTEGER` paisa (recommended: integer minor units, or
REAL rounded to 2 dp — but output must be rounded half-up to 2 dp), booleans as `INTEGER 0/1`.
MySQL used case-insensitive collation for text; use `COLLATE NOCASE` where a uniqueness or sort was
case-insensitive. Every business table has `id`, `org_id`, `created_at`, `updated_at`, `version`
(optimistic lock, starts at 0, +1 on each update; update with `WHERE version = ?` → 0 rows = 409).

```sql
CREATE TABLE expenses (
  id            TEXT PRIMARY KEY,
  org_id        TEXT NOT NULL REFERENCES organizations(id),
  property_id   TEXT REFERENCES properties(id),        -- NULL = general expense
  expense_date  TEXT NOT NULL,                           -- yyyy-MM-dd
  category      TEXT NOT NULL CHECK (length(category) <= 50),
  amount        NUMERIC NOT NULL CHECK (amount > 0),     -- 2 dp
  description   TEXT,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  version       INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_expenses_org_date ON expenses(org_id, expense_date);

CREATE TABLE maintenance_requests (
  id               TEXT PRIMARY KEY,
  org_id           TEXT NOT NULL REFERENCES organizations(id),
  code             TEXT NOT NULL CHECK (length(code) <= 20),
  tenant_id        TEXT NOT NULL REFERENCES tenants(id),
  unit_id          TEXT NOT NULL REFERENCES units(id),
  property_id      TEXT NOT NULL REFERENCES properties(id),
  title            TEXT NOT NULL CHECK (length(title) <= 200),
  type             TEXT NOT NULL,     -- ELECTRICAL|PLUMBING|GAS|LIFT|AC|WATER|GENERAL
  description      TEXT NOT NULL,
  priority         TEXT NOT NULL,     -- LOW|MEDIUM|HIGH|URGENT
  attachment       TEXT,              -- free-text link
  attachment_key   TEXT,              -- "<org>/<uuid>" (max 100)
  attachment_type  TEXT,              -- max 100
  attachment_size  INTEGER,
  attachment_name  TEXT,              -- max 255
  assigned_to      TEXT CHECK (assigned_to IS NULL OR length(assigned_to) <= 150),
  status           TEXT NOT NULL,     -- OPEN|ASSIGNED|IN_PROGRESS|COMPLETED|CLOSED
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  version          INTEGER NOT NULL DEFAULT 0,
  UNIQUE (org_id, code)
);
CREATE INDEX idx_maintenance_org_status ON maintenance_requests(org_id, status);
CREATE INDEX idx_maintenance_tenant ON maintenance_requests(tenant_id, created_at);  -- added for /api/me

CREATE TABLE maintenance_history (
  id          TEXT PRIMARY KEY,
  org_id      TEXT NOT NULL REFERENCES organizations(id),
  request_id  TEXT NOT NULL REFERENCES maintenance_requests(id) ON DELETE CASCADE,
  status      TEXT NOT NULL,
  changed_by  TEXT NOT NULL CHECK (length(changed_by) <= 150),
  note        TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  version     INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_maintenance_history_request ON maintenance_history(request_id);

CREATE TABLE notifications (
  id          TEXT PRIMARY KEY,
  org_id      TEXT NOT NULL REFERENCES organizations(id),
  user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  title       TEXT NOT NULL CHECK (length(title) <= 200),
  body        TEXT NOT NULL,
  dedup_key   TEXT CHECK (dedup_key IS NULL OR length(dedup_key) <= 100),  -- NULL = no dedup
  is_read     INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  version     INTEGER NOT NULL DEFAULT 0,
  UNIQUE (user_id, dedup_key)          -- NULLs never clash in SQLite either
);
CREATE INDEX idx_notifications_user ON notifications(user_id, created_at DESC);

CREATE TABLE audit_logs (
  id           TEXT PRIMARY KEY,
  org_id       TEXT NOT NULL REFERENCES organizations(id),
  user_id      TEXT,                     -- NULL for System
  user_name    TEXT NOT NULL,            -- max 150
  action       TEXT NOT NULL,            -- max 100
  entity_type  TEXT,                     -- max 50
  entity_id    TEXT,                     -- max 50
  details      TEXT,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  version      INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_audit_logs_org_time ON audit_logs(org_id, created_at DESC);

CREATE TABLE code_counters (
  org_id         TEXT NOT NULL REFERENCES organizations(id),
  prefix         TEXT NOT NULL,          -- max 10: MR, INV, RCPT, PAY, AG, ...
  counter_value  INTEGER NOT NULL,
  PRIMARY KEY (org_id, prefix)
);
-- next(): INSERT INTO code_counters VALUES (?, ?, :start)
--         ON CONFLICT(org_id, prefix) DO UPDATE SET counter_value = counter_value + 1
--         RETURNING counter_value;   (inside the caller's transaction)

CREATE TABLE tenant_documents (
  id             TEXT PRIMARY KEY,
  org_id         TEXT NOT NULL REFERENCES organizations(id),
  tenant_id      TEXT NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  name           TEXT NOT NULL,          -- max 150
  doc_type       TEXT NOT NULL,          -- max 30
  reference      TEXT NOT NULL,
  file_key       TEXT,                   -- NULL = reference-only document
  content_type   TEXT,
  size_bytes     INTEGER,
  original_name  TEXT,                   -- max 255
  created_at     TEXT NOT NULL,
  updated_at     TEXT NOT NULL,
  version        INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_tenant_documents_tenant ON tenant_documents(tenant_id);

CREATE TABLE user_properties (            -- manager → assigned properties
  user_id      TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  property_id  TEXT NOT NULL REFERENCES properties(id) ON DELETE CASCADE,
  PRIMARY KEY (user_id, property_id)
);

-- Optional (push replaced by polling): only if the /api/push stubs should persist anything.
CREATE TABLE push_tokens (
  id TEXT PRIMARY KEY, org_id TEXT NOT NULL, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  device_id TEXT, token TEXT NOT NULL UNIQUE, app TEXT NOT NULL /* ADMIN|TENANT */, platform TEXT,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_push_tokens_user ON push_tokens(org_id, user_id);
```

Columns of other modules' tables that this spec reads/writes (full definitions in their specs):
* `organizations`: `name`, `currency` (default `৳`), `expiry_alert_days` (default 30),
  `auto_generate_rent` (default 1), `is_vendor`, `status`, `license_expires_at`.
* `users`: `id`, `name`, `role`, `status` (`ACTIVE|INACTIVE|LOCKED|BLOCKED`), `tenant_id`.
* `properties`: `id`, `name`, `status`. `units`: `id`, `property_id`, `unit_no`, `floor`, `status`,
  `monthly_rent`, `service_charge`, `utility_charge`, `other_charge`.
* `tenants`: `id`, `code`, `name`, `mobile`, `status` and profile fields.
* `agreements`: `id`, `code`, `tenant_id`, `unit_id`, `property_id`, `start_date`, `end_date`, charges,
  `due_day`, `status`.
* `rent_invoices`: `id`, `code`, `tenant_id`, `agreement_id`, `unit_id`, `property_id`, `billing_month`,
  `due_date`, `rent_amount`, `service_charge`, `utility_charge`, `other_charge`, `paid_amount`, `status`,
  `cancel_reason`.
* `payments`: `id`, `code`, `receipt_no`, `invoice_id`, `tenant_id`, `unit_id`, `property_id`,
  `payment_date`, `amount`, `method`, `reference_no`, `remarks`, `recorded_by`, `voided`, `void_reason`.

The MySQL `change_log` table (V2, vendor data console) is not needed for these features.
