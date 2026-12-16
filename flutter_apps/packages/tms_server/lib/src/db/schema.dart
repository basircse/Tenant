/// The SQLite schema, kept close to the MySQL one the cloud server used (V1-V3) so the API's
/// rules carry over. Differences:
/// - one business per phone, but `org_id` columns stay so the code reads like the original;
/// - money is stored as integer minor units (paisa/cents) instead of DECIMAL(14,2);
/// - timestamps are ISO-8601 UTC text, dates are `YYYY-MM-DD`, booleans are 0/1;
/// - the "only one live row" rules (one active agreement per unit/tenant, one live invoice per
///   agreement and month) are partial unique indexes instead of generated columns;
/// - no vendor, licensing, device or push tables.
///
/// [migrations] index `i` brings a database from `user_version` i to i + 1. Never edit a
/// migration that has shipped; add a new one.
const migrations = <String>[_v1];

const _v1 = '''
CREATE TABLE server_settings (
    key    TEXT NOT NULL PRIMARY KEY,
    value  TEXT NOT NULL
);

CREATE TABLE organizations (
    id                  TEXT    NOT NULL PRIMARY KEY,
    name                TEXT    NOT NULL,
    contact_name        TEXT,
    phone               TEXT,
    email               TEXT,
    address             TEXT,
    status              TEXT    NOT NULL,
    currency            TEXT    NOT NULL DEFAULT '৳',
    expiry_alert_days   INTEGER NOT NULL DEFAULT 30,
    auto_generate_rent  INTEGER NOT NULL DEFAULT 1,
    created_at          TEXT    NOT NULL,
    updated_at          TEXT    NOT NULL
);

CREATE TABLE code_counters (
    org_id         TEXT    NOT NULL REFERENCES organizations (id),
    prefix         TEXT    NOT NULL,
    counter_value  INTEGER NOT NULL,
    PRIMARY KEY (org_id, prefix)
);

CREATE TABLE properties (
    id              TEXT    NOT NULL PRIMARY KEY,
    org_id          TEXT    NOT NULL REFERENCES organizations (id),
    code            TEXT    NOT NULL,
    name            TEXT    NOT NULL,
    type            TEXT    NOT NULL,
    address         TEXT    NOT NULL,
    city            TEXT    NOT NULL,
    owner_name      TEXT,
    contact_number  TEXT,
    floors          INTEGER NOT NULL,
    description     TEXT,
    status          TEXT    NOT NULL,
    created_at      TEXT    NOT NULL,
    updated_at      TEXT    NOT NULL,
    UNIQUE (org_id, code)
);

CREATE TABLE units (
    id                TEXT    NOT NULL PRIMARY KEY,
    org_id            TEXT    NOT NULL REFERENCES organizations (id),
    property_id       TEXT    NOT NULL REFERENCES properties (id),
    code              TEXT    NOT NULL,
    floor             TEXT    NOT NULL,
    unit_no           TEXT    NOT NULL COLLATE NOCASE,
    unit_type         TEXT,
    size              TEXT,
    monthly_rent      INTEGER NOT NULL,
    service_charge    INTEGER NOT NULL DEFAULT 0,
    utility_charge    INTEGER NOT NULL DEFAULT 0,
    other_charge      INTEGER NOT NULL DEFAULT 0,
    security_deposit  INTEGER NOT NULL DEFAULT 0,
    status            TEXT    NOT NULL,
    created_at        TEXT    NOT NULL,
    updated_at        TEXT    NOT NULL,
    UNIQUE (org_id, code),
    UNIQUE (property_id, unit_no)
);

CREATE TABLE tenants (
    id                 TEXT NOT NULL PRIMARY KEY,
    org_id             TEXT NOT NULL REFERENCES organizations (id),
    code               TEXT NOT NULL,
    name               TEXT NOT NULL,
    mobile             TEXT NOT NULL,
    email              TEXT,
    nid                TEXT NOT NULL,
    date_of_birth      TEXT,
    present_address    TEXT,
    emergency_contact  TEXT,
    occupation         TEXT,
    status             TEXT NOT NULL,
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    UNIQUE (org_id, code),
    UNIQUE (org_id, mobile),
    UNIQUE (org_id, nid)
);

CREATE TABLE tenant_documents (
    id             TEXT    NOT NULL PRIMARY KEY,
    org_id         TEXT    NOT NULL REFERENCES organizations (id),
    tenant_id      TEXT    NOT NULL REFERENCES tenants (id) ON DELETE CASCADE,
    name           TEXT    NOT NULL,
    doc_type       TEXT    NOT NULL,
    reference      TEXT    NOT NULL,
    file_key       TEXT,
    content_type   TEXT,
    size_bytes     INTEGER,
    original_name  TEXT,
    created_at     TEXT    NOT NULL,
    updated_at     TEXT    NOT NULL
);
CREATE INDEX idx_tenant_documents_tenant ON tenant_documents (tenant_id);

CREATE TABLE users (
    id                    TEXT    NOT NULL PRIMARY KEY,
    org_id                TEXT    NOT NULL REFERENCES organizations (id),
    name                  TEXT    NOT NULL,
    username              TEXT    NOT NULL COLLATE NOCASE UNIQUE,
    email                 TEXT    COLLATE NOCASE,
    mobile                TEXT,
    password_hash         TEXT    NOT NULL,
    role                  TEXT    NOT NULL,
    status                TEXT    NOT NULL,
    tenant_id             TEXT    UNIQUE REFERENCES tenants (id),
    failed_attempts       INTEGER NOT NULL DEFAULT 0,
    must_change_password  INTEGER NOT NULL DEFAULT 0,
    blocked_reason        TEXT,
    blocked_by            TEXT,
    blocked_at            TEXT,
    created_at            TEXT    NOT NULL,
    updated_at            TEXT    NOT NULL
);
CREATE INDEX idx_users_email ON users (email);
CREATE INDEX idx_users_mobile ON users (mobile);

CREATE TABLE user_properties (
    user_id      TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    property_id  TEXT NOT NULL REFERENCES properties (id) ON DELETE CASCADE,
    PRIMARY KEY (user_id, property_id)
);

CREATE TABLE refresh_tokens (
    id          TEXT NOT NULL PRIMARY KEY,
    user_id     TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    device_key  TEXT,
    token_hash  TEXT NOT NULL UNIQUE,
    expires_at  TEXT NOT NULL,
    revoked_at  TEXT,
    created_at  TEXT NOT NULL
);
CREATE INDEX idx_refresh_tokens_user ON refresh_tokens (user_id);

CREATE TABLE agreements (
    id                  TEXT    NOT NULL PRIMARY KEY,
    org_id              TEXT    NOT NULL REFERENCES organizations (id),
    code                TEXT    NOT NULL,
    tenant_id           TEXT    NOT NULL REFERENCES tenants (id),
    unit_id             TEXT    NOT NULL REFERENCES units (id),
    property_id         TEXT    NOT NULL REFERENCES properties (id),
    start_date          TEXT    NOT NULL,
    end_date            TEXT    NOT NULL,
    monthly_rent        INTEGER NOT NULL,
    service_charge      INTEGER NOT NULL DEFAULT 0,
    utility_charge      INTEGER NOT NULL DEFAULT 0,
    other_charge        INTEGER NOT NULL DEFAULT 0,
    security_deposit    INTEGER NOT NULL DEFAULT 0,
    advance_amount      INTEGER NOT NULL DEFAULT 0,
    due_day             INTEGER NOT NULL CHECK (due_day BETWEEN 1 AND 28),
    document_ref        TEXT,
    terms               TEXT,
    status              TEXT    NOT NULL,
    renewed_from_id     TEXT    REFERENCES agreements (id),
    terminated_on       TEXT,
    termination_reason  TEXT,
    created_at          TEXT    NOT NULL,
    updated_at          TEXT    NOT NULL,
    UNIQUE (org_id, code),
    CHECK (end_date > start_date)
);
CREATE UNIQUE INDEX uq_agreements_current_unit ON agreements (unit_id) WHERE status IN ('ACTIVE', 'EXPIRING');
CREATE UNIQUE INDEX uq_agreements_current_tenant ON agreements (tenant_id) WHERE status IN ('ACTIVE', 'EXPIRING');
CREATE INDEX idx_agreements_org_status ON agreements (org_id, status);

CREATE TABLE rent_invoices (
    id              TEXT    NOT NULL PRIMARY KEY,
    org_id          TEXT    NOT NULL REFERENCES organizations (id),
    code            TEXT    NOT NULL,
    tenant_id       TEXT    NOT NULL REFERENCES tenants (id),
    agreement_id    TEXT    NOT NULL REFERENCES agreements (id),
    unit_id         TEXT    NOT NULL REFERENCES units (id),
    property_id     TEXT    NOT NULL REFERENCES properties (id),
    billing_month   TEXT    NOT NULL,
    due_date        TEXT    NOT NULL,
    rent_amount     INTEGER NOT NULL,
    service_charge  INTEGER NOT NULL DEFAULT 0,
    utility_charge  INTEGER NOT NULL DEFAULT 0,
    other_charge    INTEGER NOT NULL DEFAULT 0,
    paid_amount     INTEGER NOT NULL DEFAULT 0,
    status          TEXT    NOT NULL,
    cancel_reason   TEXT,
    created_at      TEXT    NOT NULL,
    updated_at      TEXT    NOT NULL,
    UNIQUE (org_id, code)
);
CREATE UNIQUE INDEX uq_rent_invoices_agreement_month ON rent_invoices (agreement_id, billing_month)
    WHERE status <> 'CANCELLED';
CREATE INDEX idx_rent_invoices_org_month ON rent_invoices (org_id, billing_month);
CREATE INDEX idx_rent_invoices_tenant ON rent_invoices (tenant_id);

CREATE TABLE payments (
    id            TEXT    NOT NULL PRIMARY KEY,
    org_id        TEXT    NOT NULL REFERENCES organizations (id),
    code          TEXT    NOT NULL,
    receipt_no    TEXT    NOT NULL,
    invoice_id    TEXT    NOT NULL REFERENCES rent_invoices (id),
    tenant_id     TEXT    NOT NULL REFERENCES tenants (id),
    unit_id       TEXT    NOT NULL REFERENCES units (id),
    property_id   TEXT    NOT NULL REFERENCES properties (id),
    payment_date  TEXT    NOT NULL,
    amount        INTEGER NOT NULL CHECK (amount > 0),
    method        TEXT    NOT NULL,
    reference_no  TEXT,
    remarks       TEXT,
    recorded_by   TEXT    NOT NULL,
    voided        INTEGER NOT NULL DEFAULT 0,
    void_reason   TEXT,
    voided_at     TEXT,
    created_at    TEXT    NOT NULL,
    updated_at    TEXT    NOT NULL,
    UNIQUE (org_id, code),
    UNIQUE (org_id, receipt_no)
);
CREATE INDEX idx_payments_invoice ON payments (invoice_id);
CREATE INDEX idx_payments_org_date ON payments (org_id, payment_date);

CREATE TABLE maintenance_requests (
    id               TEXT    NOT NULL PRIMARY KEY,
    org_id           TEXT    NOT NULL REFERENCES organizations (id),
    code             TEXT    NOT NULL,
    tenant_id        TEXT    NOT NULL REFERENCES tenants (id),
    unit_id          TEXT    NOT NULL REFERENCES units (id),
    property_id      TEXT    NOT NULL REFERENCES properties (id),
    title            TEXT    NOT NULL,
    type             TEXT    NOT NULL,
    description      TEXT    NOT NULL,
    priority         TEXT    NOT NULL,
    attachment       TEXT,
    attachment_key   TEXT,
    attachment_type  TEXT,
    attachment_size  INTEGER,
    attachment_name  TEXT,
    assigned_to      TEXT,
    status           TEXT    NOT NULL,
    created_at       TEXT    NOT NULL,
    updated_at       TEXT    NOT NULL,
    UNIQUE (org_id, code)
);
CREATE INDEX idx_maintenance_org_status ON maintenance_requests (org_id, status);

CREATE TABLE maintenance_history (
    id          TEXT NOT NULL PRIMARY KEY,
    org_id      TEXT NOT NULL REFERENCES organizations (id),
    request_id  TEXT NOT NULL REFERENCES maintenance_requests (id) ON DELETE CASCADE,
    status      TEXT NOT NULL,
    changed_by  TEXT NOT NULL,
    note        TEXT,
    created_at  TEXT NOT NULL,
    updated_at  TEXT NOT NULL
);
CREATE INDEX idx_maintenance_history_request ON maintenance_history (request_id);

CREATE TABLE expenses (
    id            TEXT    NOT NULL PRIMARY KEY,
    org_id        TEXT    NOT NULL REFERENCES organizations (id),
    property_id   TEXT    REFERENCES properties (id),
    expense_date  TEXT    NOT NULL,
    category      TEXT    NOT NULL,
    amount        INTEGER NOT NULL CHECK (amount > 0),
    description   TEXT,
    created_at    TEXT    NOT NULL,
    updated_at    TEXT    NOT NULL
);
CREATE INDEX idx_expenses_org_date ON expenses (org_id, expense_date);

CREATE TABLE notifications (
    id          TEXT    NOT NULL PRIMARY KEY,
    org_id      TEXT    NOT NULL REFERENCES organizations (id),
    user_id     TEXT    NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    title       TEXT    NOT NULL,
    body        TEXT    NOT NULL,
    dedup_key   TEXT,
    is_read     INTEGER NOT NULL DEFAULT 0,
    created_at  TEXT    NOT NULL,
    updated_at  TEXT    NOT NULL,
    UNIQUE (user_id, dedup_key)
);
CREATE INDEX idx_notifications_user ON notifications (user_id, created_at DESC);

CREATE TABLE audit_logs (
    id           TEXT NOT NULL PRIMARY KEY,
    org_id       TEXT NOT NULL REFERENCES organizations (id),
    user_id      TEXT,
    user_name    TEXT NOT NULL,
    action       TEXT NOT NULL,
    entity_type  TEXT,
    entity_id    TEXT,
    details      TEXT,
    created_at   TEXT NOT NULL
);
CREATE INDEX idx_audit_logs_org_time ON audit_logs (org_id, created_at DESC);
''';
