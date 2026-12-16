# Rentals & Finance API contract (properties, units, tenants, agreements, rent, dues, payments, dashboard)

Source of truth: Spring Boot backend `server/backend/src/main/java/com/revesoft/tms/` (packages `property`,
`tenant`, `agreement`, `rent`, `payment`, `dashboard`, `common`, `security`, `storage`, `report`, `jobs`) and
Flyway migrations `V1__initial_schema.sql`, `V2__change_log.sql`, `V3__user_block.sql`.
Client usage checked against `flutter_apps/lib/data/app_store.dart` and
`packages/tms_core/lib/src/models/models.dart` / `api/api_client.dart`.

The embedded Dart server must answer these endpoints byte-compatibly enough that the apps keep working
unchanged. Where the Java behaviour is odd it is still described exactly; deviations worth considering are
marked **[NOTE]**.

---

## 0. Cross-cutting conventions

### 0.1 Authentication & roles
* Every endpoint in this document requires `Authorization: Bearer <access JWT>`. Missing/invalid/expired
  token → **401**, empty body, header `WWW-Authenticate: Bearer ...` (the client then tries `/api/auth/refresh`).
* JWT claims used here: `sub` = user id, org id, `role` (`VENDOR|ADMIN|MANAGER|TENANT`), `name` (display name,
  used for `recordedBy` and audit `user_name`), optional tenant id and device id. (Token format belongs to the
  auth spec.)
* Role gate: **every endpoint in this file is `ADMIN` or `MANAGER` only**, except
  `POST /api/payments/{id}/void` which is **`ADMIN` only**. Any other role (TENANT, VENDOR) → **403**.
  Spring answers a role-gate refusal with the Spring Boot error body (not a problem detail):
  ```json
  {"timestamp":"2026-10-05T10:15:30.123+00:00","status":403,"error":"Forbidden","message":"Access Denied","path":"/api/payments/…/void"}
  ```
  The client only reads `detail` / `title` / `message`, so `{"status":403,"error":"Forbidden","message":"Access Denied"}` is sufficient.
* Service-level double checks (only reachable if the gate is bypassed): `requireStaff` → 403 detail
  `"Only administrators and managers can do this"`; `requireAdmin` → 403 `"Only administrators can do this"`.

### 0.2 Organisation isolation
Every business row has `org_id`. All reads/writes are restricted to the caller's org (`org_id = :callerOrg`).
A record of another org is treated as **non-existent** → 404 `"<What> not found"`.

### 0.3 Manager property scope (`user_properties`)
* `scope(caller)`:
  * ADMIN → `null` (= everything in the org).
  * MANAGER → the set of `property_id` from `user_properties WHERE user_id = caller.sub` (read fresh on every
    request; empty set if none).
  * anything else → empty set.
* `inScope(scope, propertyId)` = `scope == null || (propertyId != null && scope.contains(propertyId))`.
* `checkProperty(propertyId)`: if not in scope → **403** detail `"You are not assigned to this property"`.
* List endpoints silently filter out out-of-scope rows; single-record endpoints load the row (404 if absent in
  org), then call `checkProperty` (403).
* Tenants are special (no property of their own) — see §3.0.

### 0.4 Error body (RFC 9457 problem detail)
Content-Type `application/problem+json`. Shape (null members omitted):
```json
{"type":"about:blank","title":"Bad Request","status":400,"detail":"<message>","instance":"/api/…","code":"OPTIONAL_CODE","errors":{"field":"message"}}
```
`title` is the HTTP reason phrase (`Bad Request`, `Forbidden`, `Not Found`, `Conflict`, `Payload Too Large`).
The client reads `code`, `detail` (fallback `title`, `message`) and `errors` (map field → message; if
present the client shows the field messages instead of `detail`).

| Situation | Status | detail | extra |
|---|---|---|---|
| Business rule (`BusinessException`) | as stated per rule (default 400) | the message | `code` if the rule has one |
| Bean validation failed on JSON body | 400 | `"Validation failed"` | `errors: {field: message}` — first error per field only; nested fields use dots e.g. `login.username` |
| Unparseable JSON / missing body / bad enum / bad date / bad UUID in path or query / bad type | 400 | `"Malformed request"` | — |
| Multipart missing or invalid (no `file` part, not multipart) | 400 | `"Send the file as multipart/form-data field \"file\""` | — |
| Upload bigger than 10 MB (container limit) | 413 | `"The file is too large (maximum 10 MB)"` | `code: "FILE_TOO_LARGE"` |
| Optimistic lock clash (`version`) | 409 | `"The record was changed by someone else. Reload and try again."` | — |
| DB constraint violation (unique key, FK, value too long for column) | 409 | `"The change conflicts with existing data"` | — |
| `notFound(X)` | 404 | `"X not found"` | — |

Missing *non-file* multipart text parameters (`name`, `docType`) produce Spring's default 400 Boot error body
(`{"status":400,"error":"Bad Request","message":"Required parameter 'name' is not present.",...}`).

Standard Hibernate-Validator messages used below:
`@NotNull` → `must not be null`; `@NotBlank` → `must not be blank`; `@Size(max=N)` → `size must be between 0 and N`;
`@Size(min=3,max=60)` → `size must be between 3 and 60`; `@Min(n)` → `must be greater than or equal to n`;
`@Max(n)` → `must be less than or equal to n`; `@DecimalMin("0")` → `must be greater than or equal to 0`;
`@Email` → `must be a well-formed email address` (empty string is valid); `@Past` → `must be a past date`.
Custom: `@DecimalMin("0.01", message=...)` → `must be greater than zero`; mobile pattern → `invalid mobile number`.

Validation runs **before** any service logic (so a 400 validation error wins over 404/403).

### 0.5 JSON serialisation rules
* `spring.jackson.default-property-inclusion: non_null` → **any null field is omitted** from responses (applies
  to nested objects too). Empty strings are kept.
* Unknown request fields are ignored. Missing request fields = null (primitive `int`/`boolean` = 0/false).
* UUID → string `"3f2c…-…"` (lowercase, 36 chars).
* `LocalDate` → `"2026-10-05"`; `YearMonth` → `"2026-10"`; `Instant` → ISO-8601 UTC, e.g.
  `"2026-10-05T04:15:30.123456Z"` (Java `Instant.toString()`: fraction printed in 3/6/9 digit groups, omitted when zero).
* Enums → their upper-case names (`PARTIALLY_PAID`, `BANK_TRANSFER`).
* **Money (BigDecimal) → JSON number**, not string, written with its scale: stored money values have scale 2
  (`12000.00`, `0.00`). Percentages have scale 1 (`66.7`) except the literal zero case, which is `0`.
  The apps parse with `(v as num).toDouble()`, so `12000.0`/`12000` are also accepted; emitting 2 decimals is
  recommended. Never emit strings for money.
* Request money accepts JSON numbers (Jackson also coerces numeric strings).
* Lists are returned **unpaged** (no paging in any endpoint of this file).

### 0.6 Money rules (`Money`)
* `Money.of(v)` = `(v ?? 0)` rounded to 2 decimals **HALF_UP**.
* `Money.sum(a,b,c,d)` = sum of non-null values, then `Money.of`.
* `Money.format(v, currency)` = `currency + " " + DecimalFormat("#,##0.##")` → e.g. `"৳ 12,000"`, `"৳ 12,500.5"`
  (grouping with `,`, decimal `.`, trailing zeros dropped). Used inside notification/audit/receipt text.
* Recommended SQLite storage: INTEGER minor units (poisha, ×100) or exact decimal TEXT; compute in integers.

### 0.7 Business clock & text formats
* `today` = current date in zone `tms.zone` (default **`Asia/Dhaka`**). Business dates (due dates, overdue,
  expiry, payment-date-not-in-future) use this zone. Instants (`created_at`) are UTC.
* `DATE` format = `dd-MMM-yyyy` English (`05-Oct-2026`). `MONTH` format = `MMMM yyyy` English (`October 2026`).

### 0.8 Codes (`CodeGenerator` + `code_counters`)
Per-organisation atomic counter keyed `(org_id, prefix)`: first use stores `start` and returns it; later uses
increment by 1. Result = `prefix + "-" + number`, left-padded with zeros to `pad` digits (pad 0 = no padding).
Must run inside the same transaction as the insert (a rolled-back request does not consume a number).

| Entity | prefix | start | pad | first value |
|---|---|---|---|---|
| Property | `P` | 1001 | 0 | `P-1001` |
| Unit | `U` | 1001 | 0 | `U-1001` |
| Tenant | `T` | 10001 | 0 | `T-10001` |
| Agreement | `AG` | 1001 | 0 | `AG-1001` |
| Rent invoice | `INV` | 1 | 0 | `INV-1` |
| Payment | `PAY` | 1001 | 0 | `PAY-1001` |
| Receipt no. | `RCPT` | 1 | 6 | `RCPT-000001` |
| (Maintenance, other spec) | `MR` | 1001 | 0 | `MR-1001` |

Codes are immutable after insert.

### 0.9 Audit log (`AuditService.log(action, entityType, entityId, details)`)
Inserts into `audit_logs` in the same transaction: `user_id` = caller id (null for system jobs), `user_name` =
caller JWT name (or `"System"`), `action`, `entity_type`, `entity_id` (a human code, not a UUID), `details`
(may be null). Exact strings are listed per endpoint.

### 0.10 Notifications (`NotificationService`)
* `notifyUser(userId, title, body, dedupKey)`: if `dedupKey != null` and a row exists with
  `(user_id, dedup_key)` → skip. Else insert into `notifications` (`is_read=false`). The Java server then
  pushes it via FCM after commit (push is out of scope; may be dropped).
* `notifyStaff(propertyId, …)`: every user with `role IN (ADMIN, MANAGER)` and `status = ACTIVE` in the org;
  ADMINs always; MANAGERs only if `propertyId == null` or `propertyId ∈ their user_properties`.
* `notifyTenant(tenantId, …)`: the single user with `users.tenant_id = tenantId` (any status), if any.

### 0.11 Licence checks (to be DROPPED in the Dart port — listed for reference)
* `LicenseFilter` runs on every `/api/**` request covered here: could answer 403 with codes
  `LICENSE_PENDING`, `LICENSE_REJECTED`, `LICENSE_SUSPENDED`, `LICENSE_EXPIRED`, `LICENSE_READ_ONLY`
  (writes during grace period) or `DEVICE_BLOCKED`.
* `UNIT_LIMIT` (403, `"Your plan allows N units. Contact support to upgrade."`): checked in
  `POST /api/properties/{id}/units` when requested status ≠ INACTIVE, and in `PUT /api/units/{id}` when the unit
  goes from INACTIVE to any other status. Count = units with status ≠ INACTIVE vs `organizations.max_units`.
* Also `AccountStatusFilter` (blocked users) — belongs to the auth spec.

### 0.12 Other side effects not needed by the apps
* `change_log` (V2): the Java server writes a row per entity insert/update/delete for the vendor console. Optional.
* `X-Request-Id` response header is set on every response (random 13-char id or the client's safe id). Optional.
* Optimistic locking: every entity table has `version` (incremented on each update) and `updated_at`.

---

## 1. Shared view objects

### 1.1 `PropertyView`
| field | type | notes |
|---|---|---|
| id | uuid | |
| code | string | `P-1001` |
| name | string | |
| type | enum `RESIDENTIAL\|COMMERCIAL\|APARTMENT\|SHOP\|OFFICE\|WAREHOUSE` | |
| address | string | |
| city | string | |
| ownerName | string? | omitted if null |
| contactNumber | string? | omitted if null |
| floors | int | |
| description | string? | omitted if null |
| status | `ACTIVE\|INACTIVE` | |
| units | int | count of ALL units of the property (any status) |
| occupied | int | units with status OCCUPIED |
| vacant | int | units with status AVAILABLE |

App reads: id, code, name, type, address, city, ownerName, contactNumber, floors, description, status, units, occupied.

### 1.2 `UnitView`
| field | type | notes |
|---|---|---|
| id | uuid | |
| code | string | `U-1001` |
| propertyId | uuid | |
| propertyName | string? | |
| floor | string | |
| unitNo | string | |
| unitType | string? | |
| size | string? | |
| monthlyRent, serviceCharge, utilityCharge, otherCharge | number (2dp) | |
| totalMonthly | number (2dp) | `Money.sum(rent, service, utility, other)` |
| securityDeposit | number (2dp) | |
| status | `AVAILABLE\|OCCUPIED\|RESERVED\|MAINTENANCE\|INACTIVE` | |
| currentAgreementId | uuid? | the unit's agreement with status ACTIVE or EXPIRING (first found) |
| currentTenantId | uuid? | that agreement's tenant |
| currentTenantName | string? | |

App reads all except totalMonthly/currentAgreementId.

### 1.3 `TenantView`
| field | type | notes |
|---|---|---|
| id, code (`T-10001`), name, mobile | | |
| email | string? | |
| nid | string | |
| dateOfBirth | date? | |
| presentAddress, emergencyContact, occupation | string? | |
| status | `ACTIVE\|INACTIVE\|PREVIOUS` | |
| createdAt | instant | |
| currentUnit | object? | omitted when the tenant has no ACTIVE/EXPIRING agreement |
| outstanding | number (2dp) | Σ `dueAmount` of the tenant's open invoices (PENDING/PARTIALLY_PAID/OVERDUE) |

`currentUnit` = `{agreementId, unitId, unitNo?, propertyId, propertyName?, monthlyTotal (agreement totalMonthly), endDate}`.

### 1.4 `DocumentView`
`{id, name, docType, reference, addedAt (instant = created_at), hasFile (bool), contentType?, sizeBytes? (long)}` —
`contentType`/`sizeBytes` omitted for reference-only documents.

### 1.5 `TenantDetail`
`{tenant: TenantView, portalUsername?: string, portalStatus?: "ACTIVE|INACTIVE|LOCKED|BLOCKED", documents: DocumentView[]}`
— login fields from `users WHERE tenant_id = id` (omitted when no login). Documents ordered by `created_at` ASC.

### 1.6 `AgreementView`
| field | type | notes |
|---|---|---|
| id, code (`AG-1001`) | | |
| tenantId, tenantName? | | |
| unitId, unitNo? | | |
| propertyId, propertyName? | | |
| startDate, endDate | date | |
| daysRemaining | long? | only when status ACTIVE/EXPIRING: `endDate − today` in days (may be negative); omitted otherwise |
| monthlyRent, serviceCharge, utilityCharge, otherCharge | number | |
| totalMonthly | number | Money.sum of the four |
| securityDeposit, advanceAmount | number | |
| dueDay | int 1–28 | |
| documentRef, terms | string? | |
| status | `DRAFT\|ACTIVE\|EXPIRING\|EXPIRED\|TERMINATED` | |
| renewedFromId | uuid? | |
| terminatedOn | date? | (app maps to `terminatedAt`) |
| terminationReason | string? | |

### 1.7 `InvoiceView`
| field | type | notes |
|---|---|---|
| id, code (`INV-1`) | | |
| tenantId, tenantName? | | |
| agreementId | | |
| unitId, unitNo? | | |
| propertyId, propertyName? | | |
| billingMonth | date | always first day of month, e.g. `"2026-10-01"` |
| dueDate | date | |
| rentAmount, serviceCharge, utilityCharge, otherCharge | number | |
| totalAmount | number | Money.sum of the four |
| paidAmount | number | |
| dueAmount | number | CANCELLED → `0`; else `max(0, total − paid)` (2dp; 0 written as `0.00`) |
| daysOverdue | long | open status and `today > dueDate` → `today − dueDate`; else 0 |
| status | `PENDING\|PARTIALLY_PAID\|PAID\|OVERDUE\|CANCELLED` | as stored (not recomputed on read) |
| cancelReason | string? | |

`InvoiceList` = `{totalBilled, collected, outstanding, items: InvoiceView[]}` where the three totals are
`Money.of(Σ)` of `totalAmount`, `paidAmount`, `dueAmount` over the **returned items excluding CANCELLED**.
The app reads `items` only.

`InvoicePayment` = `{id, receiptNo, paymentDate, amount, method, referenceNo?, voided}`.
`InvoiceDetail` = `{invoice: InvoiceView, payments: InvoicePayment[]}` (all payments of the invoice incl. voided,
ordered `payment_date ASC, created_at ASC`).

### 1.8 `PaymentView`
`{id, code (PAY-1001), receiptNo (RCPT-000001), invoiceId, invoiceCode?, billingMonth? (date), tenantId, tenantName?,
unitId, unitNo?, propertyId, propertyName?, paymentDate (date), amount, method (CASH|BANK_TRANSFER|BKASH|NAGAD|OTHER),
referenceNo?, remarks?, recordedBy, voided (bool), voidReason?}`

`PaymentList` = `{total: Money.of(Σ amount of non-voided items in the returned list), items: PaymentView[]}`.

### 1.9 `Receipt`
| field | type | notes |
|---|---|---|
| organization | string | `organizations.name` |
| receiptNo | string | |
| date | date | payment date |
| tenantName | string? | |
| tenantCode | string | `""` if tenant missing |
| propertyName, unitNo | string? | |
| invoiceCode | string | |
| billingMonth | string | **formatted** `MMMM yyyy`, e.g. `"October 2026"` |
| invoiceTotal | number | invoice totalAmount |
| amountPaid | number | this payment's amount |
| method | enum | |
| referenceNo | string? | |
| balanceAfter | number | invoice's **current** dueAmount at the time the receipt is built (not historical) |
| remarks | string? | |
| receivedBy | string | payment.recorded_by |
| voided | bool | |
| voidReason | string? | |
| currency | string | `organizations.currency` (default `৳`) |
| text | string | plain-text receipt, see below |

`text` (each line ends with `\n`; `X` = 36 dashes `------------------------------------`):
```
{ORGANIZATION NAME UPPER-CASED}
MONEY RECEIPT
X
Receipt No : {receiptNo}
Date       : {paymentDate yyyy-MM-dd}
Tenant     : {tenantName} ({tenantCode})
Unit       : {propertyName} • {unitNo}
Invoice    : {invoiceCode} ({October 2026})
X
Amount Paid: {Money.format(amount, cur)}
Method     : {METHOD enum name, e.g. BANK_TRANSFER}
Reference  : {referenceNo}                ← only if referenceNo non-null and non-blank
Balance    : {Money.format(invoice dueAmount, cur)}
Received by: {recordedBy}
*** VOIDED: {voidReason} ***              ← only if voided
```
(`•` is U+2022. Null values print as the literal `null`.) App reads `receiptNo`, `text`, `voided`.

---

## 2. Properties & units

All: roles ADMIN, MANAGER.

### 2.1 `GET /api/properties`
Query (all optional): `q` string, `type` PropertyType, `status` `ACTIVE|INACTIVE` (bad enum → 400 Malformed request).
Response 200: `PropertyView[]` ordered by `name` ASC (case-insensitive collation).
Filters: in scope; type; status; `q` → `trim().toLowerCase()`, non-empty → case-insensitive *contains* on any of
name, code, address, city, ownerName.

### 2.2 `GET /api/properties/{id}`
Response 200 `PropertyDetail`:
```json
{"property": PropertyView, "occupancyPercent": 66.7, "monthlyRentRoll": 45000.00, "units": UnitView[]}
```
* `occupancyPercent` = `occupied*100 / activeUnits` rounded to **1 decimal HALF_UP**, where activeUnits = units with
  status ≠ INACTIVE; if activeUnits = 0 → `0` (integer zero).
* `monthlyRentRoll` = `Money.of(Σ totalMonthly)` of the property's agreements with status ACTIVE/EXPIRING.
* `units` ordered by `floor` ASC, `unit_no` ASC (string order, case-insensitive collation).
Errors: 404 `Property not found`; 403 `You are not assigned to this property`.

### 2.3 `POST /api/properties` → **201** `PropertyDetail`
Body `PropertyRequest`:
| field | type | rules |
|---|---|---|
| name | string | `@NotBlank`, `@Size(max=150)`; stored trimmed |
| type | PropertyType | `@NotNull` |
| address | string | `@NotBlank`; stored trimmed |
| city | string | `@NotBlank`, `@Size(max=100)`; trimmed |
| ownerName | string? | stored as-is (VARCHAR 150) |
| contactNumber | string? | as-is (VARCHAR 30) |
| floors | int | `@Min(1) @Max(300)` (missing → 0 → `must be greater than or equal to 1`) |
| description | string? | as-is |

Side effects: code `P-xxxx`; status ACTIVE; if caller is MANAGER, insert `user_properties(caller, newId)`;
audit `("Created Property","Property",code,name)`. The app reads `response.property.id`.

### 2.4 `PUT /api/properties/{id}` → 200 `PropertyDetail`
Same body; full replace of the 8 fields (nullable fields become null if omitted). Load rules as 2.2.
Audit `("Updated Property","Property",code,name)`.

### 2.5 `POST /api/properties/{id}/status` → 200 `PropertyDetail`
Body `{"status": "ACTIVE"|"INACTIVE"}` (`@NotNull`).
If `INACTIVE` and any unit of the property is OCCUPIED → 400 `Cannot deactivate a property that has occupied units`.
Sets status (even if unchanged). Audit `("Activated Property"|"Deactivated Property","Property",code,name)`.

### 2.6 `GET /api/properties/{id}/units` → 200 `UnitView[]`
Load property (404/403); units ordered floor ASC, unit_no ASC.

### 2.7 `POST /api/properties/{id}/units` → **201** `UnitView`
Body `UnitRequest`:
| field | type | rules |
|---|---|---|
| floor | string | `@NotBlank @Size(max=20)`; trimmed |
| unitNo | string | `@NotBlank @Size(max=30)`; trimmed |
| unitType | string? | as-is (VARCHAR 50) |
| size | string? | as-is (VARCHAR 50) |
| monthlyRent | number | `@NotNull`, ≥ 0.01 (`must be greater than zero`); stored `Money.of` |
| serviceCharge, utilityCharge, otherCharge, securityDeposit | number? | ≥ 0; null → 0.00 |
| status | UnitStatus? | null → AVAILABLE |

Order of checks: load property (404/403) → [licence UNIT_LIMIT if status ≠ INACTIVE — drop] → code `U-xxxx` →
status OCCUPIED → 400 `A unit becomes Occupied automatically when an agreement is activated` → duplicate
`unitNo` within the property (case-insensitive) → **409** `Unit {unitNo} already exists in this property` → insert.
Audit `("Created Unit","Unit",code, propertyName + " " + unitNo)`.
(No check on property status; units may be added to an INACTIVE property.)

### 2.8 `GET /api/units` → 200 `UnitView[]`
All units of in-scope properties, sorted by property name, then floor, then unitNo (plain, case-sensitive string
compare). Used by the apps' cache.

### 2.9 `GET /api/units/{unitId}` → 200 `UnitView`
404 `Unit not found`; 403 if the unit's property is out of scope.

### 2.10 `PUT /api/units/{unitId}` → 200 `UnitView`
Body `UnitRequest` (full replace; omitted charges → 0.00, omitted unitType/size → null).
`newStatus = body.status ?? current status`. Rules in order:
1. current OCCUPIED and newStatus ≠ OCCUPIED → 400 `Unit is occupied. Terminate the agreement to change its status.`
2. current ≠ OCCUPIED and newStatus = OCCUPIED → 400 `A unit becomes Occupied automatically when an agreement is activated`
3. [licence UNIT_LIMIT if INACTIVE → non-INACTIVE — drop]
4. duplicate unitNo in property (case-insensitive, excluding itself) → 409 `Unit {unitNo} already exists in this property`.
Audit `("Updated Unit","Unit",code,unitNo)`. (The app always sends the current `status`.)

### 2.11 `DELETE /api/units/{unitId}` → **204** (no body)
If any agreement (any status) references the unit → 409 `Unit has agreement history; set it Inactive instead`.
Hard delete. Audit `("Deleted Unit","Unit",code,unitNo)`.

---

## 3. Tenants

### 3.0 Manager visibility of tenants
A MANAGER can see/edit a tenant if the tenant has **no agreements at all**, or **any** of the tenant's agreements
(any status) has `property_id ∈ scope`. Otherwise single-record loads → 403
`You are not assigned to this tenant's property`; lists omit it. ADMIN sees all.
`load(id)`: 404 `Tenant not found` → visibility check.

### 3.1 `GET /api/tenants`
Query: `q` string?, `status` `ACTIVE|INACTIVE|PREVIOUS`?, `propertyId` uuid?.
Response 200 `TenantView[]` ordered by name ASC (case-insensitive). Filters in order: visibility (3.0); status;
`propertyId` → only tenants whose `currentUnit.propertyId == propertyId`; `q` (trim, lower) contains-match on
name, code, mobile, email, nid, currentUnit.unitNo.
`outstanding` = Σ dueAmount of the tenant's open invoices, `Money.of`.

### 3.2 `GET /api/tenants/{id}` → 200 `TenantDetail`

### 3.3 `POST /api/tenants` → **201** `TenantDetail`
Body `TenantRequest`:
| field | type | rules |
|---|---|---|
| name | string | `@NotBlank @Size(max=150)`; trimmed |
| mobile | string | `@NotBlank`, regex full-match `\+?\d{10,14}` (msg `invalid mobile number`), checked on the raw value; stored trimmed |
| email | string? | `@Email`; blank → stored null, else trimmed |
| nid | string | `@NotBlank @Size(max=50)`; trimmed |
| dateOfBirth | date? | `@Past` (strictly before today) |
| presentAddress | string? | as-is |
| emergencyContact | string? | as-is (VARCHAR 200) |
| occupation | string? | as-is (VARCHAR 100) |
| status | TenantStatus? | see below |
| login | `{username, password}`? | nested-validated: `username` `@NotBlank @Size(min=3,max=60)`; `password` `@NotBlank` (error keys `login.username`, `login.password`) |

Rules (order): uniqueness in org — another tenant with same trimmed `mobile` (exact) → 409
`Another tenant already uses this mobile number`; same `nid` (case-insensitive) → 409
`Another tenant already uses this NID/Passport number`. Code `T-xxxxx`. Status: null or ACTIVE → **INACTIVE**;
INACTIVE/PREVIOUS kept.
If `login` given → create portal user (see 3.3a). Audit `("Created Tenant","Tenant",code,name)`.
Notification `notifyStaff(null, "New tenant registered", "{name} ({code}) was registered.", null)`.
App reads `response.tenant.id`.

#### 3.3a Tenant portal login creation (`UserService.createTenantLogin`)
1. Password policy: length ≥ 8 else 400 `Password must be at least 8 characters`; must contain a letter and a digit
   else 400 `Password must contain letters and numbers`.
2. Username = trimmed; unique **globally across all orgs, case-insensitive** → 409 `Username "{username}" is already taken`.
3. Tenant must exist in org (404 `Tenant not found`); if a user already has this `tenant_id` → 409
   `This tenant already has a login ({otherUsername})`.
4. Insert `users`: name = tenant name (trimmed), username, email/mobile = tenant's (blank→null), role `TENANT`,
   status `ACTIVE`, `tenant_id`, `password_hash` = BCrypt(password), `must_change_password = true`,
   `failed_attempts = 0`, no user_properties.
5. Audit `("Created User","User",username,"Tenant portal login")` (written before the "Created Tenant" entry).

### 3.4 `PUT /api/tenants/{id}` → 200 `TenantDetail`
Same body. Load (404/403) → uniqueness checks (excluding itself) → apply fields → status rule: if the tenant has
**no** ACTIVE/EXPIRING agreement and `status != null`: `ACTIVE` → 400
`A tenant becomes Active automatically when an agreement is activated`; else set it. With a current agreement the
status field is ignored. If `login` present: tenant already has a login → 409 `This tenant already has a portal login`;
else create as 3.3a. Audit `("Updated Tenant","Tenant",code,name)`.

### 3.5 `POST /api/tenants/{id}/documents` → **201** `DocumentView`
Body `{name: @NotBlank @Size(max=150), docType: @NotBlank @Size(max=30), reference: @NotBlank}` — all stored trimmed,
no file. Audit `("Uploaded Tenant Document","Tenant",tenantCode,name)`.

### 3.6 `POST /api/tenants/{id}/documents/upload` (multipart/form-data) → **201** `DocumentView`
Parts: `file` (required file), `name` (required text), `docType` (required text), `reference` (optional text).
Order of checks:
1. load tenant (404/403)
2. `name.trim()` empty or > 150 chars → 400 `Document name is required (max 150 characters)`
3. `docType.trim()` empty or > 30 → 400 `Document type is required (max 30 characters)`
4. file empty → 400 code `FILE_EMPTY` `Choose a file to upload`
5. size > 10 MB (10 485 760 B) → 413 code `FILE_TOO_LARGE` `The file is too large (maximum 10 MB)`
6. type: declared part Content-Type (lower-cased, params stripped; `image/jpg`/`image/pjpeg` → `image/jpeg`)
   must be one of `application/pdf`, `image/jpeg`, `image/png`, `image/webp` **and** equal the sniffed type from
   magic bytes: `%PDF-` → pdf; `FF D8 FF` → jpeg; `89 50 4E 47 0D 0A 1A 0A` → png; `RIFF????WEBP` → webp.
   Otherwise 400 code `FILE_TYPE` `Only PDF, JPEG, PNG or WebP files can be uploaded`.
   **[NOTE]** The Flutter client uses `http.MultipartFile.fromBytes` without a content type, so it sends
   `application/octet-stream`; the Java server rejects that. For the port, consider accepting
   `application/octet-stream`/missing declared type and using the sniffed type (keep rejecting unknown signatures).
7. Store bytes at `<storageDir>/<orgId>/<randomUuid>`; `file_key` = `"<orgId>/<uuid>"`. If the transaction fails
   the file is deleted.
8. Row: name, docType (trimmed); `reference` = trimmed `reference` if non-blank, else cleaned original filename,
   else `name`; `content_type` = normalised declared type; `size_bytes`; `original_name` = cleaned filename
   (last path segment after `/` or `\`, characters matching `[\p{Cntrl}"<>|:*?;]` removed, trimmed; empty/`.`/`..` → null;
   longer than 255 → last 255 chars).
Audit `("Uploaded Tenant Document","Tenant",tenantCode, name + " (file)")`.

### 3.7 `GET /api/tenants/{id}/documents/{documentId}/file` → 200 binary
Load tenant (404/403); document must exist in org and belong to that tenant else 404 `Document not found`;
no `file_key` → 404 `File not found`; file missing on disk → 404 `File not found`.
Headers: `Content-Type: <stored content_type>`, `Content-Length`, `Content-Disposition: attachment; filename="<name>"`
(non-ASCII name → `attachment; filename*=UTF-8''<percent-encoded>`). Download name: cleaned `original_name`
with the extension appended if it doesn't already end with `.<ext>` (ext: pdf, jpg — `.jpeg` also accepted —, png,
webp); if no original name → `<document name with chars other than letters/digits/space/._- removed or "file">.<ext>`.

### 3.8 `DELETE /api/tenants/{id}/documents/{documentId}` → **204**
Same lookup as 3.7 (404 `Document not found`). Delete row; delete stored file after commit (if any).
Audit `("Removed Tenant Document","Tenant",tenantCode,docName)`.

---

## 4. Agreements

### 4.1 `GET /api/agreements`
Query: `status` AgreementStatus?, `propertyId` uuid?, `tenantId` uuid?, `q` string?.
200 `AgreementView[]`. Filters: in scope (by agreement.property_id), status, propertyId, tenantId, then `q`
(trim/lower contains on code, tenantName, unitNo, propertyName). Sort: current (ACTIVE/EXPIRING) first, then
`endDate` ASC (stable sort; ties in DB order).

### 4.2 `GET /api/agreements/{id}` → 200 `AgreementView`
`load`: 404 `Agreement not found`; 403 `You are not assigned to this property`.

### 4.3 `POST /api/agreements` → **201** `AgreementView`
Body `AgreementRequest`:
| field | type | rules / default |
|---|---|---|
| tenantId | uuid | `@NotNull` |
| unitId | uuid | `@NotNull` |
| startDate | date | `@NotNull` |
| endDate | date | `@NotNull` |
| monthlyRent | number? | ≥ 0.01 (`must be greater than zero`); null → unit.monthlyRent |
| serviceCharge, utilityCharge, otherCharge, securityDeposit | number? | ≥ 0; null → unit's value |
| advanceAmount | number? | ≥ 0; null → 0 |
| dueDay | int? | `@Min(1) @Max(28)`; null → 5 |
| documentRef, terms | string? | as-is |
| activate | bool | false = save DRAFT; true = activate immediately |

All money stored with `Money.of`.
Order: unit exists in org (404 `Unit not found`) → unit's property in scope (403) → tenant exists in org
(404 `Tenant not found`; **no** manager visibility check on the tenant) → code `AG-xxxx` → apply:
`endDate <= startDate` → 400 `End date must be after start date`; resulting monthlyRent ≤ 0 → 400
`Monthly rent must be greater than zero`; `property_id` = unit.property_id; status DRAFT.
If `activate`: run **validateActivation** (4.5) before inserting. Insert. Audit
`("Created Agreement","Agreement",code, tenantName + " • " + unitNo)`. If `activate`: **doActivate** (4.5).

### 4.4 `PUT /api/agreements/{id}` → 200 `AgreementView` (edit draft)
Load (404/403). Status ≠ DRAFT → 400 `Only draft agreements can be edited. Renew or terminate instead.`
Then unit (404) + scope (403) + tenant (404) checks as 4.3, full re-apply (defaults re-taken from the unit).
Audit `("Updated Agreement","Agreement",code,null)`. If body `activate` true → behaves as 4.5 and returns its result.
(The app sends `activate:false` and then calls 4.5 separately.)

### 4.5 `POST /api/agreements/{id}/activate` → 200 `AgreementView`
No body needed (the app sends `{}`). Load (404/403). Status ≠ DRAFT → 400 `Only draft agreements can be activated`.

**validateActivation(a, unit)** in order:
1. another agreement (≠ a) of the same unit with status ACTIVE/EXPIRING → 409
   `Unit {unitNo} already has an active agreement ({otherCode})`
2. another agreement (≠ a) of the same tenant ACTIVE/EXPIRING → 409 `Tenant already has an active agreement ({otherCode})`
3. unit status INACTIVE or MAINTENANCE → 400 `Unit {unitNo} is inactive and cannot be let` /
   `Unit {unitNo} is maintenance and cannot be let`
4. property INACTIVE → 400 `Property {propertyName} is inactive`
5. `endDate < today` → 400 `Agreement end date is in the past`
(A start date in the future is allowed. RESERVED/AVAILABLE/OCCUPIED-without-agreement units are allowed.)

**doActivate(a, unit, tenant)**: agreement → ACTIVE; unit → OCCUPIED; tenant → ACTIVE; audit
`("Activated Agreement","Agreement",code, tenantName + " moved into " + unitNo)`; `notifyTenant(tenant,
"Agreement activated", "Your rental agreement {code} for unit {unitNo} is now active.", null)`; then run
**agreement refreshStatuses** (4.8) for the whole org (may immediately flip it to EXPIRING with notifications).

### 4.6 `POST /api/agreements/{id}/terminate` → 200 `AgreementView`
Body `{reason: @NotBlank string, date?: date}`.
Load (404/403). Status not in (DRAFT, ACTIVE, EXPIRING) → 400 `Only draft or active agreements can be terminated`.
Set status TERMINATED, `terminated_on = date ?? today` (no validation of the date), `termination_reason = reason.trim()`.
If it was ACTIVE/EXPIRING → **release** (4.9). Audit `("Terminated Agreement","Agreement",code, reason)` (untrimmed).
`notifyTenant(tenant, "Agreement terminated", "Agreement {code} was terminated on {dd-MMM-yyyy}.", null)` (also for drafts).

### 4.7 `POST /api/agreements/{id}/renew` → 200 `AgreementView` **of the new agreement**
Body `{newEndDate: @NotNull date, monthlyRent?: number ≥ 0.01 ("must be greater than zero")}`.
Order:
1. load old (404/403); status not in (ACTIVE, EXPIRING, EXPIRED) → 400 `Only active, expiring or expired agreements can be renewed`
2. another current agreement on the unit (≠ old) → 409 `The unit has been let to another tenant`
3. another current agreement of the tenant (≠ old) → 409 `The tenant already has another active agreement`
4. `start = old.endDate + 1 day`; `newEndDate <= start` → 400 `New end date must be after {start dd-MMM-yyyy}`
5. old.status = EXPIRED (unit/tenant NOT released)
6. new agreement: code `AG-xxxx`; same tenant/unit/property; `startDate = start`; `endDate = newEndDate`;
   `monthlyRent = Money.of(body.monthlyRent) ?? old.monthlyRent`; service/utility/other/securityDeposit, dueDay,
   terms copied; `advanceAmount = 0`; `documentRef = null`; `renewed_from_id = old.id`; status ACTIVE.
7. unit → OCCUPIED; tenant → ACTIVE (no unit/property status validation).
8. Audit `("Renewed Agreement","Agreement",newCode, "Renewed from {oldCode} until {newEnd dd-MMM-yyyy}")`.
9. `notifyTenant("Agreement renewed", "Your agreement was renewed until {newEnd dd-MMM-yyyy} ({newCode}).", null)`.
10. agreement refreshStatuses (4.8).
The app reads `response.id`.

### 4.8 Agreement `refreshStatuses()` (also run by the daily job)
`alertLimit = today + organizations.expiry_alert_days` (default 30). For every org agreement with status ACTIVE/EXPIRING
(all properties, not scoped), `label = "{code} ({tenantName or -}, {unitNo or -})"`:
* `endDate < today` → status EXPIRED; **release** (4.9); audit `("Agreement Expired","Agreement",code,null)`;
  `notifyStaff(propertyId, "Agreement expired", "{label} expired on {endDate}.", "expired:{agreementId}")`;
  `notifyTenant(tenantId, "Agreement expired", "Your agreement {code} expired on {endDate}.", "expired:{agreementId}")`.
* else `endDate <= alertLimit` → status EXPIRING; `notifyStaff(propertyId, "Agreement expiring soon",
  "{label} ends on {endDate}.", "expiring:{id}")`; `notifyTenant(tenantId, "Agreement expiring soon",
  "Your agreement {code} ends on {endDate}. Contact management to renew.", "expiring:{id}")`.
* else → status ACTIVE.
(Dates in `dd-MMM-yyyy`.)

### 4.9 release(agreement)
If the unit now has no ACTIVE/EXPIRING agreement → unit status AVAILABLE. If the tenant now has no ACTIVE/EXPIRING
agreement → tenant status PREVIOUS.

---

## 5. Rent invoices & dues

### 5.1 `GET /api/rents` → 200 `InvoiceList`
Query: `month` `yyyy-MM`?, `propertyId`?, `status` InvoiceStatus?, `tenantId`?, `q`?.
Base set: all invoices (or those with `billing_month = month-01`), then in scope, propertyId, status, tenantId,
then `q` (trim/lower contains on code, tenantName, unitNo, propertyName). Sort: billingMonth DESC, then tenantName ASC
(null → ""; case-sensitive). Totals computed over the filtered list (excluding CANCELLED). The app calls it with no
query and reads `items`.

### 5.2 `GET /api/rents/{id}` → 200 `InvoiceDetail`
404 `Invoice not found`; 403 scope.

### 5.3 `POST /api/rents/generate` → **200** `{"month":"2026-10","created":3}`
Body `{"month": "yyyy-MM"}` (`@NotNull`; unparseable → 400 Malformed request). Any month (past/future) is accepted.
Algorithm (`generate(month, system=false)`):
* `first = month-01`, `last = last day of month`; scope = caller's (system job: no scope).
* For each org agreement with status **ACTIVE or EXPIRING** (not DRAFT/EXPIRED/TERMINATED) in scope:
  * covers month iff `startDate <= last && endDate >= first`; else skip.
  * skip if a **non-cancelled** invoice already exists for (agreement, billing_month=first) — a cancelled one does not block.
  * create invoice: code `INV-n`; tenant/agreement/unit/property from agreement; `billing_month = first`;
    `due_date = month-day(clamp(dueDay,1,28))`; `rent_amount = monthlyRent`, service/utility/other charges copied
    from the agreement; **no proration** (full month amounts even for partial months); `paid_amount = 0`; status PENDING.
  * `notifyTenant(tenantId, "Rent generated", "Rent for {October 2026}: {Money.format(total)}, due {dd-MMM-yyyy}.", null)`.
* If created > 0: audit `("Generated Rent","Rent","2026-10", "{n} invoice(s)")` (system job appends `" (automatic)"`).
* Then run **rent refreshStatuses** (5.6) for all open invoices in the org.
The app reads `created`.

### 5.4 `POST /api/rents/{id}/cancel` → 200 `InvoiceDetail`
Body `{reason: @NotBlank}`. Load (404/403). Status not open (PAID/CANCELLED) → 400 `Invoice is paid` /
`Invoice is cancelled`. `paid_amount > 0` → 409 `Invoice has payments. Void the payments first.`
Set CANCELLED, `cancel_reason = reason.trim()`. Audit `("Cancelled Invoice","Rent",code,reason)`. No notification.

### 5.5 `GET /api/dues` → 200 `InvoiceList`
Query: `propertyId`?, `unitId`?, `tenantId`?, `month` `yyyy-MM`?, `status`?.
Invoices with status PENDING/PARTIALLY_PAID/OVERDUE **and dueAmount > 0**, in scope, then each filter.
Sort: daysOverdue DESC, then dueAmount DESC. (Not used by the Flutter admin app; keep for compatibility.)

### 5.6 Rent status rules
`statusFor(invoice, today)`:
1. `paid_amount >= totalAmount` → PAID
2. `due_date < today` → OVERDUE
3. `paid_amount > 0` → PARTIALLY_PAID
4. else PENDING

`recalculate(invoice)` (after a payment or void): if CANCELLED → nothing; else `paid_amount = Money.of(Σ amount of
non-voided payments)`, `status = statusFor(today)`.

`rent refreshStatuses()` (after generate and daily): for every open invoice in the org: `status = statusFor(today)`;
skip if no longer open. Then `overdue = status == OVERDUE`; `dueSoon = today <= dueDate <= today+3`. With
`month = MONTH(billingMonth)`, `due = Money.format(dueAmount)`, `who = "{tenantName}, unit {unitNo}"`:
* overdue → `notifyTenant("Payment overdue", "Rent for {month} ({due}) was due on {dueDate dd-MMM-yyyy}.", "overdue:{invoiceId}")`
  and `notifyStaff(propertyId, "Overdue rent", "Invoice {code} ({who}): {due} for {month} is overdue.", "overdue:{invoiceId}")`.
* dueSoon (not overdue) → `notifyTenant("Rent due", "Rent for {month} ({due}) is due on {dueDate}.", "due:{invoiceId}")`
  and `notifyStaff(propertyId, "Rent due soon", "Invoice {code} ({who}): {due} for {month} is due on {dueDate}.", "due:{invoiceId}")`.
Statuses are **not** recomputed on GET; `daysOverdue` is computed live.

### 5.7 Daily job (scheduler, not an endpoint)
At startup and daily at 00:15 in `tms.zone`, for each organisation (skipping vendor/pending/rejected/suspended orgs —
licence parts may be dropped), as user "System" (user_id null, ADMIN, no scope):
1. agreement refreshStatuses (4.8)
2. if `organizations.auto_generate_rent` (default true) → `generate(currentMonth, system=true)` (includes rent
   refreshStatuses); else rent refreshStatuses only.

---

## 6. Payments

### 6.1 `GET /api/payments` → 200 `PaymentList`
Query: `from` date?, `to` date? (ISO `yyyy-MM-dd`, inclusive), `method`?, `propertyId`?, `tenantId`?,
`includeVoided` bool default **false**. Base order `payment_date DESC, created_at DESC`; filters: scope, voided
(excluded unless includeVoided), from, to, method, propertyId, tenantId. `total` = Σ non-voided amounts of returned items.
The app calls `?includeVoided=true` and reads `items`.

### 6.2 `GET /api/payments/{id}` → 200 `PaymentView`
404 `Payment not found`; 403 scope.

### 6.3 `POST /api/payments` → **201** `Receipt`
Body:
| field | type | rules |
|---|---|---|
| invoiceId | uuid | `@NotNull` |
| amount | number | `@NotNull`, ≥ 0.01 (`must be greater than zero`) |
| paymentDate | date? | null → today |
| method | `CASH\|BANK_TRANSFER\|BKASH\|NAGAD\|OTHER` | `@NotNull` |
| referenceNo | string? | |
| remarks | string? | |
Order:
1. invoice in org (404 `Invoice not found`) → scope (403)
2. invoice not open → 400 `Invoice is paid` / `Invoice is cancelled` (enum lower-cased, `_`→space)
3. `amount = Money.of(amount)`; `amount > invoice.dueAmount` → 400 `Amount exceeds the outstanding balance ({Money.format(due, currency)})`
   (overpayment never allowed; one payment = one invoice, no allocation across invoices)
4. method ≠ CASH and referenceNo null/blank → 400 `Transaction/reference number is required for {METHOD}`
5. date > today → 400 `Payment date cannot be in the future`
6. Insert: code `PAY-xxxx` (generated first), then receipt no `RCPT-nnnnnn`; tenant/unit/property copied from the
   invoice; `reference_no = referenceNo?.trim()` (empty string stays empty string); remarks as-is;
   `recorded_by` = caller's JWT name; voided false.
7. recalculate invoice (5.6).
8. Audit `("Payment Entry","Payment",payCode, "{Money.format(amount)} for {invoiceCode} ({receiptNo})")`.
9. `notifyTenant(tenantId, "Payment received", "We received {Money.format(amount)} ({receiptNo}). Outstanding for
   {MONTH(billingMonth)}: {Money.format(invoice dueAmount after recalculation)}.", null)`.
Response: the `Receipt` (1.9). The app reads `receiptNo` and then refreshes lists.

### 6.4 `GET /api/payments/{id}/receipt` → 200 `Receipt`
Load (404/403). `balanceAfter` = invoice's current due.

### 6.5 `GET /api/payments/{id}/receipt.pdf` → 200 `application/pdf`
Load as 6.4. Headers: `Content-Type: application/pdf`, `Content-Length`, `Content-Disposition: attachment;
filename="receipt-{receiptNo with chars other than A-Za-z0-9- removed}.pdf"` (e.g. `receipt-RCPT-000001.pdf`).

**Layout** (recreate with Dart `pdf`; Java uses Helvetica, Latin-1 only):
* Page **A5** portrait, margins left 30, right 30, top 30, bottom 40 pt.
* Text sanitising (`safe`): `৳` → `Tk`, `•`/`–`/`—` → `-`, any other char ≥ U+0100 → `?`, null → `""`.
  (With a Unicode font in Dart this sanitising is optional, but keep `Tk` for parity.)
* Line 1: organisation name UPPER-CASED, Helvetica-Bold 15, centred.
* Line 2: `MONEY RECEIPT`, Helvetica-Bold 11, colour RGB(60,60,60), centred.
* Blank line (9 pt).
* Borderless 2-column table, 100 % width, columns 35 % / 65 %, cell padding 3; label Helvetica-Bold 9, value Helvetica 9,
  left-aligned. Rows:
  1. `Receipt No` — receiptNo
  2. `Date` — payment date `yyyy-MM-dd`
  3. `Tenant` — `tenantName` + (` (tenantCode)` if code non-blank)
  4. `Property / Unit` — `{propertyName} - {unitNo}` (nulls as empty)
  5. `Invoice` — `{invoiceCode} ({October 2026})`
  6. `Invoice total` — `{cur} {#,##0.00}`
  7. `Amount paid` — `{cur} {#,##0.00}`
  8. `Method` — enum with `_` → space (`BANK TRANSFER`)
  9. `Reference` — only if non-blank
  10. `Balance after` — `{cur} {#,##0.00}`
  11. `Remarks` — only if non-blank
  12. `Received by` — recordedBy
  (`cur` = sanitised currency, `৳` → `Tk`; money always 2 decimals with `,` grouping.)
* If voided: blank line, then `VOIDED: {voidReason}` Helvetica-Bold 12 **red**, centred.
* Footer on every page at `bottom − 20`: left `"{orgName} - generated {yyyy-MM-dd HH:mm}"` (time in tms.zone), right
  `"Page {n}"`, both Helvetica 8 grey.

### 6.6 `POST /api/payments/{id}/void` → 200 `PaymentView` — **ADMIN only**
Body `{reason: @NotBlank}`. Load (404/403). Already voided → 400 `Payment is already voided`.
Set `voided = true`, `void_reason = reason.trim()`, `voided_at = now (UTC)`. Recalculate the invoice (5.6) — it may go
back to PENDING/PARTIALLY_PAID/OVERDUE. Audit `("Payment Modification","Payment",payCode,
"Voided {Money.format(amount)}: {reason}")`. No notification. Receipt numbers are never reused.

---

## 7. Dashboard

### 7.1 `GET /api/dashboard` → 200
(Not called by the Flutter admin app at present; keep for compatibility.) All figures scoped to the caller's properties.
```json
{
  "properties": 3, "units": 20, "occupied": 15, "vacant": 4, "occupancyPercent": 75.0,
  "activeTenants": 15, "month": "2026-10",
  "expectedRent": 180000.00, "collectedRent": 120000.00, "outstandingRent": 75000.00,
  "pendingMaintenance": 2, "expiringAgreements": 3,
  "expiringSoon": [{"agreementId":"…","code":"AG-1003","tenantName":"…","propertyName":"…","unitNo":"A-2","endDate":"2026-10-30","daysLeft":25}],
  "topOverdue": [{"invoiceId":"…","code":"INV-7","tenantName":"…","propertyName":"…","unitNo":"B-1","billingMonth":"2026-09-01","dueAmount":12000.00,"daysOverdue":30}],
  "trend": [{"month":"2026-05","billed":0.00,"collected":0.00}, … 6 entries oldest→current]
}
```
Definitions (`today`, `month = current YearMonth`):
* `properties` = count of in-scope properties (any status).
* `units` = in-scope units with status ≠ INACTIVE; `occupied` = of those OCCUPIED; `vacant` = AVAILABLE.
* `occupancyPercent` = `occupied*100/units`, 1 dp HALF_UP; `0` if units = 0.
* `activeTenants` = distinct tenant ids of in-scope ACTIVE/EXPIRING agreements.
* `inv` = in-scope invoices with status ≠ CANCELLED.
* `expectedRent` / `collectedRent` = Money.of Σ totalAmount / paidAmount of `inv` with billing month = current month.
* `outstandingRent` = Money.of Σ dueAmount of `inv` with open status (all months).
* `pendingMaintenance` = in-scope maintenance requests with status not COMPLETED/CLOSED.
* `expiringAgreements` = count of in-scope agreements with status EXPIRING; `expiringSoon` = first 5 of them by endDate ASC,
  `daysLeft = endDate − today`.
* `topOverdue` = in-scope OVERDUE invoices sorted by dueAmount DESC, max 5.
* `trend` = for i = 5..0: month − i, `billed` = Σ totalAmount, `collected` = Σ paidAmount of `inv` in that month (Money.of).
* Name fields may be absent if lookups fail.

---

## 8. Database tables (SQLite-ready)

Conventions: ids `CHAR(36)` text UUID (lowercase); instants TEXT ISO-8601 UTC (`2026-10-05T04:15:30.123456Z`);
dates TEXT `YYYY-MM-DD`; money see §0.6 (MySQL `DECIMAL(14,2)`; suggested INTEGER minor units or TEXT); booleans
INTEGER 0/1. MySQL used a case-insensitive collation for all text: use `COLLATE NOCASE` where uniqueness/sorting is
case-insensitive (marked ci). Every entity table also has `created_at`, `updated_at` (NOT NULL) and
`version INTEGER NOT NULL DEFAULT 0`. Enable `PRAGMA foreign_keys = ON`.

### organizations (subset needed here)
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| name | VARCHAR(150) | NOT NULL |
| currency | VARCHAR(10) | NOT NULL DEFAULT '৳' |
| expiry_alert_days | INTEGER | NOT NULL DEFAULT 30 |
| auto_generate_rent | INTEGER(bool) | NOT NULL DEFAULT 1 |
| max_units | INTEGER | NULL (licence, droppable) |
(other columns — contact, status, licence fields — belong to the org/licence spec.)

### code_counters
| column | type | constraints |
|---|---|---|
| org_id | CHAR(36) | NOT NULL, FK organizations |
| prefix | VARCHAR(10) | NOT NULL |
| counter_value | INTEGER | NOT NULL |
PK (org_id, prefix). SQLite: `INSERT INTO code_counters VALUES(?,?,?) ON CONFLICT(org_id,prefix) DO UPDATE SET counter_value = counter_value + 1 RETURNING counter_value`.

### properties
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| code | VARCHAR(20) | NOT NULL |
| name | VARCHAR(150) ci | NOT NULL |
| type | VARCHAR(20) | NOT NULL (enum) |
| address | TEXT | NOT NULL |
| city | VARCHAR(100) | NOT NULL |
| owner_name | VARCHAR(150) | |
| contact_number | VARCHAR(30) | |
| floors | INTEGER | NOT NULL |
| description | TEXT | |
| status | VARCHAR(20) | NOT NULL (`ACTIVE`/`INACTIVE`) |
UNIQUE (org_id, code).

### units
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| property_id | CHAR(36) | NOT NULL FK properties |
| code | VARCHAR(20) | NOT NULL |
| floor | VARCHAR(20) ci | NOT NULL |
| unit_no | VARCHAR(30) ci | NOT NULL |
| unit_type | VARCHAR(50) | |
| size | VARCHAR(50) | |
| monthly_rent | money | NOT NULL |
| service_charge, utility_charge, other_charge, security_deposit | money | NOT NULL DEFAULT 0 |
| status | VARCHAR(20) | NOT NULL |
UNIQUE (org_id, code); UNIQUE (property_id, unit_no COLLATE NOCASE).

### tenants
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| code | VARCHAR(20) | NOT NULL |
| name | VARCHAR(150) ci | NOT NULL |
| mobile | VARCHAR(30) | NOT NULL |
| email | VARCHAR(150) | |
| nid | VARCHAR(50) ci | NOT NULL |
| date_of_birth | DATE | |
| present_address | TEXT | |
| emergency_contact | VARCHAR(200) | |
| occupation | VARCHAR(100) | |
| status | VARCHAR(20) | NOT NULL (`ACTIVE`/`INACTIVE`/`PREVIOUS`) |
UNIQUE (org_id, code); UNIQUE (org_id, mobile); UNIQUE (org_id, nid COLLATE NOCASE).

### tenant_documents
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| tenant_id | CHAR(36) | NOT NULL FK tenants ON DELETE CASCADE |
| name | VARCHAR(150) | NOT NULL |
| doc_type | VARCHAR(30) | NOT NULL |
| reference | TEXT | NOT NULL |
| file_key | VARCHAR(100) | `<org id>/<uuid>` or NULL |
| content_type | VARCHAR(100) | |
| size_bytes | INTEGER | |
| original_name | VARCHAR(255) | |
INDEX (tenant_id). Files on disk at `<storage dir>/<org id>/<uuid>` (Java default `./data/files`).

### users (columns touched here; full table in the auth/users spec)
`id` PK, `org_id`, `name` VARCHAR(150), `username` VARCHAR(60) **globally** UNIQUE ci, `email`, `mobile`,
`password_hash` VARCHAR(100) (BCrypt), `role` (`VENDOR|ADMIN|MANAGER|TENANT`), `status` (`ACTIVE|INACTIVE|LOCKED|BLOCKED`),
`tenant_id` CHAR(36) UNIQUE FK tenants, `failed_attempts` INTEGER DEFAULT 0, `must_change_password` bool DEFAULT 0,
V3: `blocked_reason`, `blocked_by`, `blocked_at`, `blocked_by_vendor` bool DEFAULT 0. INDEX (email), INDEX (mobile).

### user_properties
| column | type | constraints |
|---|---|---|
| user_id | CHAR(36) | NOT NULL FK users ON DELETE CASCADE |
| property_id | CHAR(36) | NOT NULL FK properties ON DELETE CASCADE |
PK (user_id, property_id).

### agreements
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| code | VARCHAR(20) | NOT NULL |
| tenant_id | CHAR(36) | NOT NULL FK tenants |
| unit_id | CHAR(36) | NOT NULL FK units |
| property_id | CHAR(36) | NOT NULL FK properties |
| start_date, end_date | DATE | NOT NULL; CHECK (end_date > start_date) |
| monthly_rent | money | NOT NULL |
| service_charge, utility_charge, other_charge, security_deposit, advance_amount | money | NOT NULL DEFAULT 0 |
| due_day | INTEGER | NOT NULL, CHECK (due_day BETWEEN 1 AND 28) |
| document_ref, terms | TEXT | |
| status | VARCHAR(20) | NOT NULL (`DRAFT|ACTIVE|EXPIRING|EXPIRED|TERMINATED`) |
| renewed_from_id | CHAR(36) | FK agreements |
| terminated_on | DATE | |
| termination_reason | TEXT | |
UNIQUE (org_id, code); INDEX (org_id, status);
MySQL generated columns → SQLite partial unique indexes:
`CREATE UNIQUE INDEX uq_agreements_current_unit ON agreements(unit_id) WHERE status IN ('ACTIVE','EXPIRING');`
`CREATE UNIQUE INDEX uq_agreements_current_tenant ON agreements(tenant_id) WHERE status IN ('ACTIVE','EXPIRING');`
(At most one current agreement per unit and per tenant. Note: in renew the old row is set EXPIRED before the new ACTIVE row is inserted.)

### rent_invoices
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| code | VARCHAR(20) | NOT NULL |
| tenant_id, agreement_id, unit_id, property_id | CHAR(36) | NOT NULL FKs |
| billing_month | DATE | NOT NULL (first day of month) |
| due_date | DATE | NOT NULL |
| rent_amount | money | NOT NULL |
| service_charge, utility_charge, other_charge, paid_amount | money | NOT NULL DEFAULT 0 |
| status | VARCHAR(20) | NOT NULL (`PENDING|PARTIALLY_PAID|PAID|OVERDUE|CANCELLED`) |
| cancel_reason | TEXT | |
UNIQUE (org_id, code); INDEX (org_id, billing_month); INDEX (tenant_id);
`CREATE UNIQUE INDEX uq_rent_invoices_agreement_month ON rent_invoices(agreement_id, billing_month) WHERE status <> 'CANCELLED';`

### payments
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| code | VARCHAR(20) | NOT NULL |
| receipt_no | VARCHAR(20) | NOT NULL |
| invoice_id, tenant_id, unit_id, property_id | CHAR(36) | NOT NULL FKs |
| payment_date | DATE | NOT NULL |
| amount | money | NOT NULL, CHECK (amount > 0) |
| method | VARCHAR(20) | NOT NULL (`CASH|BANK_TRANSFER|BKASH|NAGAD|OTHER`) |
| reference_no | VARCHAR(100) | |
| remarks | TEXT | |
| recorded_by | VARCHAR(150) | NOT NULL |
| voided | INTEGER(bool) | NOT NULL DEFAULT 0 |
| void_reason | TEXT | |
| voided_at | TIMESTAMP | |
UNIQUE (org_id, code); UNIQUE (org_id, receipt_no); INDEX (invoice_id); INDEX (org_id, payment_date).

### notifications
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| user_id | CHAR(36) | NOT NULL FK users ON DELETE CASCADE |
| title | VARCHAR(200) | NOT NULL |
| body | TEXT | NOT NULL |
| dedup_key | VARCHAR(100) | NULL = no dedup |
| is_read | INTEGER(bool) | NOT NULL DEFAULT 0 |
INDEX (user_id, created_at DESC); UNIQUE (user_id, dedup_key) (NULLs never clash in SQLite either).

### audit_logs
| column | type | constraints |
|---|---|---|
| id | CHAR(36) | PK |
| org_id | CHAR(36) | NOT NULL FK |
| user_id | CHAR(36) | NULL |
| user_name | VARCHAR(150) | NOT NULL |
| action | VARCHAR(100) | NOT NULL |
| entity_type | VARCHAR(50) | |
| entity_id | VARCHAR(50) | |
| details | TEXT | |
INDEX (org_id, created_at DESC).

### maintenance_requests (read only here, for the dashboard)
`property_id`, `status` (`OPEN|ASSIGNED|IN_PROGRESS|COMPLETED|CLOSED`); pending = not COMPLETED/CLOSED. Full table in the maintenance spec.

### change_log (V2, optional)
`id` INTEGER PK AUTOINCREMENT, `org_id`, `table_name`, `row_id`, `op` (`INSERT|UPDATE|DELETE`), `changes` JSON TEXT
(`{"col":{"old":…,"new":…}}`, secrets `***`, `version`/`updated_at` ignored), `actor_id`, `actor_name`, `actor_role`,
`session_id`, `created_at`. No FKs.

---

## 9. Endpoint index

| Method | Path | Roles | Success | Body → Response |
|---|---|---|---|---|
| GET | /api/properties?q&type&status | A,M | 200 | PropertyView[] |
| GET | /api/properties/{id} | A,M | 200 | PropertyDetail |
| POST | /api/properties | A,M | 201 | PropertyRequest → PropertyDetail |
| PUT | /api/properties/{id} | A,M | 200 | PropertyRequest → PropertyDetail |
| POST | /api/properties/{id}/status | A,M | 200 | {status} → PropertyDetail |
| GET | /api/properties/{id}/units | A,M | 200 | UnitView[] |
| POST | /api/properties/{id}/units | A,M | 201 | UnitRequest → UnitView |
| GET | /api/units | A,M | 200 | UnitView[] |
| GET | /api/units/{id} | A,M | 200 | UnitView |
| PUT | /api/units/{id} | A,M | 200 | UnitRequest → UnitView |
| DELETE | /api/units/{id} | A,M | 204 | — |
| GET | /api/tenants?q&status&propertyId | A,M | 200 | TenantView[] |
| GET | /api/tenants/{id} | A,M | 200 | TenantDetail |
| POST | /api/tenants | A,M | 201 | TenantRequest → TenantDetail |
| PUT | /api/tenants/{id} | A,M | 200 | TenantRequest → TenantDetail |
| POST | /api/tenants/{id}/documents | A,M | 201 | DocumentRequest → DocumentView |
| POST | /api/tenants/{id}/documents/upload | A,M | 201 | multipart → DocumentView |
| GET | /api/tenants/{id}/documents/{docId}/file | A,M | 200 | binary |
| DELETE | /api/tenants/{id}/documents/{docId} | A,M | 204 | — |
| GET | /api/agreements?status&propertyId&tenantId&q | A,M | 200 | AgreementView[] |
| GET | /api/agreements/{id} | A,M | 200 | AgreementView |
| POST | /api/agreements | A,M | 201 | AgreementRequest → AgreementView |
| PUT | /api/agreements/{id} | A,M | 200 | AgreementRequest → AgreementView |
| POST | /api/agreements/{id}/activate | A,M | 200 | — → AgreementView |
| POST | /api/agreements/{id}/terminate | A,M | 200 | {reason,date?} → AgreementView |
| POST | /api/agreements/{id}/renew | A,M | 200 | {newEndDate,monthlyRent?} → AgreementView (new) |
| GET | /api/rents?month&propertyId&status&tenantId&q | A,M | 200 | InvoiceList |
| GET | /api/rents/{id} | A,M | 200 | InvoiceDetail |
| POST | /api/rents/generate | A,M | 200 | {month} → {month,created} |
| POST | /api/rents/{id}/cancel | A,M | 200 | {reason} → InvoiceDetail |
| GET | /api/dues?propertyId&unitId&tenantId&month&status | A,M | 200 | InvoiceList |
| GET | /api/payments?from&to&method&propertyId&tenantId&includeVoided | A,M | 200 | PaymentList |
| GET | /api/payments/{id} | A,M | 200 | PaymentView |
| POST | /api/payments | A,M | 201 | PaymentRequest → Receipt |
| GET | /api/payments/{id}/receipt | A,M | 200 | Receipt |
| GET | /api/payments/{id}/receipt.pdf | A,M | 200 | PDF |
| POST | /api/payments/{id}/void | **A** | 200 | {reason} → PaymentView |
| GET | /api/dashboard | A,M | 200 | Dashboard |

(A = ADMIN, M = MANAGER. Tenant-portal equivalents under `/api/me/...` reuse `TenantView`, `AgreementView` (non-draft,
startDate DESC), `InvoiceList`, `PaymentList`, `Receipt` and the receipt PDF but are outside this file.)
