-- ============================================================
-- Enterprise ERP & CRM System with Fraud Detection & Credit Risk
-- Database Schema — PostgreSQL 15+
-- Author: NusantaraERP Team
-- Version: 2.0.0
-- ============================================================

-- Extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE EXTENSION IF NOT EXISTS "pg_trgm";   -- full-text search on names

-- ============================================================
-- ENUM TYPES
-- ============================================================
CREATE TYPE user_role      AS ENUM ('superadmin','admin','analyst','sales','finance','ops','readonly');
CREATE TYPE user_status    AS ENUM ('active','suspended','pending','deactivated');
CREATE TYPE account_type   AS ENUM ('savings','checking','loan','investment','wallet');
CREATE TYPE account_status AS ENUM ('active','frozen','closed','pending_kyc');
CREATE TYPE txn_type       AS ENUM ('debit','credit','transfer','fee','reversal','settlement');
CREATE TYPE txn_status     AS ENUM ('pending','completed','failed','reversed','flagged');
CREATE TYPE fraud_status   AS ENUM ('clean','suspicious','flagged','confirmed_fraud','false_positive');
CREATE TYPE lead_status    AS ENUM ('new','contacted','qualified','proposal','negotiation','won','lost','nurturing');
CREATE TYPE lead_source    AS ENUM ('website','referral','event','social','cold_call','partner','inbound','outbound');
CREATE TYPE loan_status    AS ENUM ('draft','submitted','under_review','approved','disbursed','active','closed','defaulted','written_off');
CREATE TYPE loan_type      AS ENUM ('personal','business','mortgage','auto','payroll','bnpl','micro');
CREATE TYPE risk_grade     AS ENUM ('AAA','AA','A','BBB','BB','B','CCC','D');
CREATE TYPE kyc_status     AS ENUM ('not_started','pending','verified','rejected','expired');
CREATE TYPE currency_code  AS ENUM ('IDR','USD','SGD','EUR');

-- ============================================================
-- 1. USERS
-- ============================================================
CREATE TABLE users (
    id              UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    employee_id     VARCHAR(20)     UNIQUE,                     -- e.g. EMP-2024-001
    full_name       VARCHAR(200)    NOT NULL,
    email           VARCHAR(254)    NOT NULL,
    phone           VARCHAR(20),
    password_hash   TEXT            NOT NULL,
    role            user_role       NOT NULL DEFAULT 'readonly',
    status          user_status     NOT NULL DEFAULT 'pending',
    department      VARCHAR(100),
    branch_code     VARCHAR(20),
    avatar_url      TEXT,
    last_login_at   TIMESTAMPTZ,
    last_login_ip   INET,
    failed_logins   SMALLINT        NOT NULL DEFAULT 0,
    mfa_secret      TEXT,                                       -- TOTP secret (encrypted)
    mfa_enabled     BOOLEAN         NOT NULL DEFAULT FALSE,
    password_changed_at TIMESTAMPTZ,
    notes           TEXT,
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,                                -- soft delete

    CONSTRAINT users_email_unique UNIQUE (email),
    CONSTRAINT users_failed_logins_check CHECK (failed_logins >= 0 AND failed_logins <= 10),
    CONSTRAINT users_phone_format CHECK (phone ~ '^\+?[0-9\s\-]{8,20}$' OR phone IS NULL)
);

-- ============================================================
-- 2. CUSTOMERS  (end-users / account holders)
-- ============================================================
CREATE TABLE customers (
    id              UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    cif_number      VARCHAR(30)     UNIQUE NOT NULL,            -- Customer Information File
    full_name       VARCHAR(200)    NOT NULL,
    email           VARCHAR(254),
    phone           VARCHAR(20)     NOT NULL,
    date_of_birth   DATE,
    gender          CHAR(1)         CHECK (gender IN ('M','F','O')),
    national_id     VARCHAR(50)     UNIQUE,                     -- NIK / Passport
    npwp            VARCHAR(30)     UNIQUE,                     -- Tax ID (Indonesia)
    address         TEXT,
    city            VARCHAR(100),
    province        VARCHAR(100),
    postal_code     VARCHAR(10),
    country_code    CHAR(2)         NOT NULL DEFAULT 'ID',
    kyc_status      kyc_status      NOT NULL DEFAULT 'not_started',
    kyc_verified_at TIMESTAMPTZ,
    kyc_verified_by UUID            REFERENCES users(id),
    risk_score      NUMERIC(5,2)    DEFAULT 50.00               -- 0–100, higher = riskier
                    CHECK (risk_score >= 0 AND risk_score <= 100),
    credit_score    SMALLINT        CHECK (credit_score BETWEEN 300 AND 900),
    risk_grade      risk_grade,
    is_blacklisted  BOOLEAN         NOT NULL DEFAULT FALSE,
    blacklist_reason TEXT,
    monthly_income  NUMERIC(18,2),
    employment_type VARCHAR(50),
    employer_name   VARCHAR(200),
    created_by      UUID            REFERENCES users(id),
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CONSTRAINT customers_email_unique UNIQUE (email),
    CONSTRAINT customers_income_positive CHECK (monthly_income IS NULL OR monthly_income >= 0)
);

-- ============================================================
-- 3. ACCOUNTS
-- ============================================================
CREATE TABLE accounts (
    id              UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    account_number  VARCHAR(30)     UNIQUE NOT NULL,
    customer_id     UUID            NOT NULL REFERENCES customers(id) ON DELETE RESTRICT,
    account_type    account_type    NOT NULL,
    status          account_status  NOT NULL DEFAULT 'pending_kyc',
    currency        currency_code   NOT NULL DEFAULT 'IDR',
    balance         NUMERIC(20,2)   NOT NULL DEFAULT 0.00,
    available_balance NUMERIC(20,2) NOT NULL DEFAULT 0.00,
    hold_amount     NUMERIC(20,2)   NOT NULL DEFAULT 0.00,
    credit_limit    NUMERIC(20,2),
    interest_rate   NUMERIC(6,4),                               -- annual %, e.g. 0.0850 = 8.5%
    opened_at       TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    closed_at       TIMESTAMPTZ,
    last_txn_at     TIMESTAMPTZ,
    branch_code     VARCHAR(20),
    product_code    VARCHAR(20),
    metadata        JSONB,                                      -- flexible extra attributes
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT accounts_balance_check CHECK (balance >= 0 OR account_type IN ('checking','loan')),
    CONSTRAINT accounts_hold_positive CHECK (hold_amount >= 0),
    CONSTRAINT accounts_available_check CHECK (available_balance <= balance + COALESCE(credit_limit,0))
);

-- ============================================================
-- 4. TRANSACTIONS
-- ============================================================
CREATE TABLE transactions (
    id              UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    txn_ref         VARCHAR(40)     UNIQUE NOT NULL,            -- human-readable ref
    account_id      UUID            NOT NULL REFERENCES accounts(id) ON DELETE RESTRICT,
    counterpart_account_id UUID     REFERENCES accounts(id),    -- for transfers
    txn_type        txn_type        NOT NULL,
    amount          NUMERIC(20,2)   NOT NULL,
    fee             NUMERIC(20,2)   NOT NULL DEFAULT 0.00,
    currency        currency_code   NOT NULL DEFAULT 'IDR',
    exchange_rate   NUMERIC(12,6)   DEFAULT 1.000000,
    balance_before  NUMERIC(20,2)   NOT NULL,
    balance_after   NUMERIC(20,2)   NOT NULL,
    status          txn_status      NOT NULL DEFAULT 'pending',
    fraud_status    fraud_status    NOT NULL DEFAULT 'clean',
    fraud_score     NUMERIC(5,2)    DEFAULT 0.00
                    CHECK (fraud_score >= 0 AND fraud_score <= 100),
    channel         VARCHAR(50),                                -- mobile, web, atm, branch, api
    device_id       VARCHAR(100),
    ip_address      INET,
    location_lat    NUMERIC(10,7),
    location_lng    NUMERIC(10,7),
    merchant_id     VARCHAR(50),
    merchant_name   VARCHAR(200),
    merchant_category VARCHAR(10),                             -- MCC code
    description     TEXT,
    notes           TEXT,
    initiated_by    UUID            REFERENCES users(id),
    processed_at    TIMESTAMPTZ,
    reversed_at     TIMESTAMPTZ,
    reversed_by     UUID            REFERENCES users(id),
    reversal_reason TEXT,
    metadata        JSONB,
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT txn_amount_positive  CHECK (amount > 0),
    CONSTRAINT txn_fee_positive     CHECK (fee >= 0),
    CONSTRAINT txn_self_transfer    CHECK (account_id <> counterpart_account_id)
);

-- ============================================================
-- 5. FRAUD ALERTS
-- ============================================================
CREATE TABLE fraud_alerts (
    id              UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    transaction_id  UUID            NOT NULL REFERENCES transactions(id) ON DELETE CASCADE,
    account_id      UUID            NOT NULL REFERENCES accounts(id),
    customer_id     UUID            NOT NULL REFERENCES customers(id),
    rule_code       VARCHAR(50)     NOT NULL,                   -- e.g. VEL-001, GEO-002
    rule_name       VARCHAR(200)    NOT NULL,
    severity        VARCHAR(10)     NOT NULL CHECK (severity IN ('low','medium','high','critical')),
    fraud_score     NUMERIC(5,2)    NOT NULL CHECK (fraud_score BETWEEN 0 AND 100),
    triggered_at    TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    reviewed_by     UUID            REFERENCES users(id),
    reviewed_at     TIMESTAMPTZ,
    resolution      VARCHAR(20)     CHECK (resolution IN ('confirmed','dismissed','escalated')),
    resolution_note TEXT,
    is_auto_blocked BOOLEAN         NOT NULL DEFAULT FALSE,
    model_version   VARCHAR(20),
    feature_vector  JSONB,                                      -- ML features snapshot
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fraud_alerts_review_complete
        CHECK ((reviewed_by IS NULL AND reviewed_at IS NULL AND resolution IS NULL) OR
               (reviewed_by IS NOT NULL AND reviewed_at IS NOT NULL AND resolution IS NOT NULL))
);

-- ============================================================
-- 6. LEADS  (CRM)
-- ============================================================
CREATE TABLE leads (
    id              UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    lead_number     VARCHAR(20)     UNIQUE NOT NULL,            -- e.g. LED-2024-08291
    full_name       VARCHAR(200)    NOT NULL,
    email           VARCHAR(254),
    phone           VARCHAR(20)     NOT NULL,
    company_name    VARCHAR(200),
    job_title       VARCHAR(100),
    monthly_income  NUMERIC(18,2),
    product_interest VARCHAR(100),                             -- loan type, account type
    status          lead_status     NOT NULL DEFAULT 'new',
    source          lead_source     NOT NULL DEFAULT 'website',
    score           SMALLINT        NOT NULL DEFAULT 0
                    CHECK (score BETWEEN 0 AND 100),           -- lead scoring
    assigned_to     UUID            REFERENCES users(id),
    converted_to    UUID            REFERENCES customers(id),  -- if converted
    converted_at    TIMESTAMPTZ,
    estimated_value NUMERIC(18,2),                             -- expected loan/product value
    priority        VARCHAR(10)     NOT NULL DEFAULT 'medium'
                    CHECK (priority IN ('low','medium','high','urgent')),
    last_contact_at TIMESTAMPTZ,
    next_followup_at TIMESTAMPTZ,
    lost_reason     TEXT,
    utm_source      VARCHAR(100),
    utm_campaign    VARCHAR(100),
    notes           TEXT,
    created_by      UUID            REFERENCES users(id),
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CONSTRAINT leads_email_or_phone CHECK (email IS NOT NULL OR phone IS NOT NULL),
    CONSTRAINT leads_converted_check
        CHECK ((status = 'won' AND converted_to IS NOT NULL) OR status <> 'won')
);

-- ============================================================
-- 7. LEAD ACTIVITIES  (CRM timeline)
-- ============================================================
CREATE TABLE lead_activities (
    id          UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    lead_id     UUID        NOT NULL REFERENCES leads(id) ON DELETE CASCADE,
    user_id     UUID        NOT NULL REFERENCES users(id),
    activity_type VARCHAR(50) NOT NULL
                CHECK (activity_type IN ('call','email','meeting','whatsapp','sms','note','status_change','score_change')),
    subject     VARCHAR(300),
    body        TEXT,
    outcome     VARCHAR(100),
    duration_minutes SMALLINT,
    scheduled_at TIMESTAMPTZ,
    completed_at TIMESTAMPTZ,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ============================================================
-- 8. LOANS
-- ============================================================
CREATE TABLE loans (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    loan_number         VARCHAR(30)     UNIQUE NOT NULL,
    customer_id         UUID            NOT NULL REFERENCES customers(id) ON DELETE RESTRICT,
    account_id          UUID            REFERENCES accounts(id),    -- linked disbursement account
    lead_id             UUID            REFERENCES leads(id),       -- originating lead
    loan_type           loan_type       NOT NULL,
    status              loan_status     NOT NULL DEFAULT 'draft',
    principal           NUMERIC(20,2)   NOT NULL CHECK (principal > 0),
    approved_amount     NUMERIC(20,2),
    disbursed_amount    NUMERIC(20,2),
    outstanding_balance NUMERIC(20,2)   NOT NULL DEFAULT 0,
    interest_rate       NUMERIC(6,4)    NOT NULL,                   -- annual rate
    effective_rate      NUMERIC(6,4),                               -- APR / EIR
    tenure_months       SMALLINT        NOT NULL CHECK (tenure_months BETWEEN 1 AND 360),
    monthly_installment NUMERIC(20,2),
    origination_fee     NUMERIC(20,2)   NOT NULL DEFAULT 0,
    insurance_fee       NUMERIC(20,2)   NOT NULL DEFAULT 0,

    -- Credit Risk
    credit_score_at_application SMALLINT,
    risk_grade          risk_grade,
    dti_ratio           NUMERIC(5,4),                               -- Debt-to-Income
    ltv_ratio           NUMERIC(5,4),                               -- Loan-to-Value (mortgage)
    pd_score            NUMERIC(6,5),                               -- Probability of Default 0–1
    lgd_score           NUMERIC(6,5),                               -- Loss Given Default
    expected_loss       NUMERIC(20,2),

    -- Dates
    application_date    DATE            NOT NULL DEFAULT CURRENT_DATE,
    approved_date       DATE,
    disbursement_date   DATE,
    first_payment_date  DATE,
    maturity_date       DATE,
    closed_date         DATE,

    -- Delinquency
    dpd                 SMALLINT        NOT NULL DEFAULT 0,          -- Days Past Due
    bucket              VARCHAR(10)     DEFAULT 'current'
                        CHECK (bucket IN ('current','1-30','31-60','61-90','91-120','120+')),
    total_paid          NUMERIC(20,2)   NOT NULL DEFAULT 0,
    total_interest_paid NUMERIC(20,2)   NOT NULL DEFAULT 0,

    -- Process
    reviewed_by         UUID            REFERENCES users(id),
    approved_by         UUID            REFERENCES users(id),
    disbursed_by        UUID            REFERENCES users(id),
    rejection_reason    TEXT,
    collateral_type     VARCHAR(100),
    collateral_value    NUMERIC(20,2),
    purpose             TEXT,
    notes               TEXT,
    metadata            JSONB,
    created_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT loans_approved_lte_principal CHECK (approved_amount IS NULL OR approved_amount <= principal * 1.1),
    CONSTRAINT loans_disbursed_lte_approved CHECK (disbursed_amount IS NULL OR approved_amount IS NULL OR disbursed_amount <= approved_amount),
    CONSTRAINT loans_dpd_positive CHECK (dpd >= 0),
    CONSTRAINT loans_dti_range CHECK (dti_ratio IS NULL OR (dti_ratio >= 0 AND dti_ratio <= 1)),
    CONSTRAINT loans_pd_range  CHECK (pd_score  IS NULL OR (pd_score  >= 0 AND pd_score  <= 1))
);

-- ============================================================
-- 9. LOAN REPAYMENT SCHEDULE
-- ============================================================
CREATE TABLE loan_schedules (
    id              UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    loan_id         UUID        NOT NULL REFERENCES loans(id) ON DELETE CASCADE,
    installment_no  SMALLINT    NOT NULL,
    due_date        DATE        NOT NULL,
    principal_due   NUMERIC(20,2) NOT NULL,
    interest_due    NUMERIC(20,2) NOT NULL,
    fee_due         NUMERIC(20,2) NOT NULL DEFAULT 0,
    total_due       NUMERIC(20,2) GENERATED ALWAYS AS (principal_due + interest_due + fee_due) STORED,
    principal_paid  NUMERIC(20,2) NOT NULL DEFAULT 0,
    interest_paid   NUMERIC(20,2) NOT NULL DEFAULT 0,
    fee_paid        NUMERIC(20,2) NOT NULL DEFAULT 0,
    paid_at         TIMESTAMPTZ,
    payment_txn_id  UUID        REFERENCES transactions(id),
    dpd             SMALLINT    NOT NULL DEFAULT 0,
    penalty         NUMERIC(20,2) NOT NULL DEFAULT 0,
    waived_amount   NUMERIC(20,2) NOT NULL DEFAULT 0,
    status          VARCHAR(20) NOT NULL DEFAULT 'pending'
                    CHECK (status IN ('pending','paid','partial','overdue','written_off')),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT loan_schedules_installment_unique UNIQUE (loan_id, installment_no),
    CONSTRAINT loan_schedules_amounts_positive CHECK (principal_due >= 0 AND interest_due >= 0)
);

-- ============================================================
-- 10. PRODUCTS  (ERP — what the fintech sells)
-- ============================================================
CREATE TABLE products (
    id              UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    product_code    VARCHAR(30) UNIQUE NOT NULL,
    name            VARCHAR(200) NOT NULL,
    category        VARCHAR(100),
    description     TEXT,
    unit_price      NUMERIC(18,2) NOT NULL CHECK (unit_price >= 0),
    cost_price      NUMERIC(18,2) CHECK (cost_price >= 0),
    stock_qty       INT         NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),
    reorder_point   INT         NOT NULL DEFAULT 10,
    reorder_qty     INT         NOT NULL DEFAULT 50,
    is_active       BOOLEAN     NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ============================================================
-- 11. AUDIT LOG
-- ============================================================
CREATE TABLE audit_logs (
    id          BIGSERIAL   PRIMARY KEY,
    user_id     UUID        REFERENCES users(id),
    action      VARCHAR(100) NOT NULL,
    table_name  VARCHAR(100),
    record_id   UUID,
    old_data    JSONB,
    new_data    JSONB,
    ip_address  INET,
    user_agent  TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ============================================================
-- 12. AI RECOMMENDATIONS
-- ============================================================
CREATE TABLE ai_recommendations (
    id              UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    rec_type        VARCHAR(50) NOT NULL
                    CHECK (rec_type IN ('followup_lead','restock_product','fraud_review','credit_approve','upsell','churn_risk')),
    ref_type        VARCHAR(50) NOT NULL,    -- 'lead', 'product', 'customer', etc.
    ref_id          UUID        NOT NULL,
    title           VARCHAR(300) NOT NULL,
    body            TEXT,
    confidence      NUMERIC(5,4) NOT NULL CHECK (confidence BETWEEN 0 AND 1),
    priority        VARCHAR(10) NOT NULL DEFAULT 'medium',
    is_actioned     BOOLEAN     NOT NULL DEFAULT FALSE,
    actioned_by     UUID        REFERENCES users(id),
    actioned_at     TIMESTAMPTZ,
    expires_at      TIMESTAMPTZ,
    metadata        JSONB,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ============================================================
-- INDEXES — performance-critical queries
-- ============================================================

-- users
CREATE INDEX idx_users_email         ON users(email)          WHERE deleted_at IS NULL;
CREATE INDEX idx_users_role_status   ON users(role, status);
CREATE INDEX idx_users_branch        ON users(branch_code)    WHERE deleted_at IS NULL;

-- customers
CREATE INDEX idx_customers_cif       ON customers(cif_number);
CREATE INDEX idx_customers_phone     ON customers(phone);
CREATE INDEX idx_customers_national_id ON customers(national_id) WHERE national_id IS NOT NULL;
CREATE INDEX idx_customers_risk      ON customers(risk_score, credit_score);
CREATE INDEX idx_customers_kyc       ON customers(kyc_status)  WHERE deleted_at IS NULL;
CREATE INDEX idx_customers_fullname_trgm ON customers USING GIN(full_name gin_trgm_ops);

-- accounts
CREATE INDEX idx_accounts_customer   ON accounts(customer_id);
CREATE INDEX idx_accounts_number     ON accounts(account_number);
CREATE INDEX idx_accounts_type_status ON accounts(account_type, status);
CREATE INDEX idx_accounts_balance    ON accounts(balance)      WHERE status = 'active';

-- transactions (heavily queried)
CREATE INDEX idx_txn_account         ON transactions(account_id, created_at DESC);
CREATE INDEX idx_txn_ref             ON transactions(txn_ref);
CREATE INDEX idx_txn_status_fraud    ON transactions(status, fraud_status);
CREATE INDEX idx_txn_created_at      ON transactions(created_at DESC);
CREATE INDEX idx_txn_amount_channel  ON transactions(amount, channel);
CREATE INDEX idx_txn_merchant        ON transactions(merchant_category, merchant_id) WHERE merchant_id IS NOT NULL;
CREATE INDEX idx_txn_ip              ON transactions(ip_address) WHERE ip_address IS NOT NULL;
CREATE INDEX idx_txn_fraud_score     ON transactions(fraud_score) WHERE fraud_score > 50;
-- Partial index: only flagged/suspicious — keeps index tiny
CREATE INDEX idx_txn_flagged         ON transactions(account_id, created_at)
    WHERE fraud_status IN ('suspicious','flagged','confirmed_fraud');
-- BRIN for time-series scans (huge tables)
CREATE INDEX idx_txn_brin            ON transactions USING BRIN(created_at);

-- fraud_alerts
CREATE INDEX idx_fraud_txn           ON fraud_alerts(transaction_id);
CREATE INDEX idx_fraud_account       ON fraud_alerts(account_id, triggered_at DESC);
CREATE INDEX idx_fraud_unreviewed    ON fraud_alerts(severity, triggered_at)
    WHERE reviewed_at IS NULL;

-- leads
CREATE INDEX idx_leads_status        ON leads(status)          WHERE deleted_at IS NULL;
CREATE INDEX idx_leads_assigned      ON leads(assigned_to, next_followup_at);
CREATE INDEX idx_leads_score         ON leads(score DESC)      WHERE deleted_at IS NULL;
CREATE INDEX idx_leads_source        ON leads(source, status);
CREATE INDEX idx_leads_created_at    ON leads(created_at DESC);
CREATE INDEX idx_leads_phone_trgm    ON leads USING GIN(phone gin_trgm_ops);

-- lead_activities
CREATE INDEX idx_lead_act_lead       ON lead_activities(lead_id, created_at DESC);
CREATE INDEX idx_lead_act_user       ON lead_activities(user_id, created_at DESC);

-- loans
CREATE INDEX idx_loans_customer      ON loans(customer_id);
CREATE INDEX idx_loans_status        ON loans(status, loan_type);
CREATE INDEX idx_loans_dpd           ON loans(dpd)             WHERE dpd > 0;
CREATE INDEX idx_loans_risk          ON loans(risk_grade, pd_score);
CREATE INDEX idx_loans_maturity      ON loans(maturity_date)   WHERE status = 'active';
CREATE INDEX idx_loans_disbursement  ON loans(disbursement_date);

-- loan_schedules
CREATE INDEX idx_sched_loan          ON loan_schedules(loan_id, installment_no);
CREATE INDEX idx_sched_due           ON loan_schedules(due_date, status)
    WHERE status IN ('pending','partial','overdue');

-- products
CREATE INDEX idx_products_code       ON products(product_code);
CREATE INDEX idx_products_reorder    ON products(stock_qty, reorder_point)
    WHERE is_active = TRUE;

-- audit_logs (append-only)
CREATE INDEX idx_audit_user          ON audit_logs(user_id, created_at DESC);
CREATE INDEX idx_audit_table_record  ON audit_logs(table_name, record_id);
CREATE INDEX idx_audit_brin          ON audit_logs USING BRIN(created_at);

-- ai_recommendations
CREATE INDEX idx_ai_rec_type_ref     ON ai_recommendations(rec_type, ref_id);
CREATE INDEX idx_ai_rec_unactioned   ON ai_recommendations(priority, confidence DESC)
    WHERE is_actioned = FALSE AND (expires_at IS NULL OR expires_at > NOW());

-- ============================================================
-- TRIGGERS — auto-update updated_at
-- ============================================================
CREATE OR REPLACE FUNCTION trg_set_updated_at()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = NOW(); RETURN NEW; END;
$$;

DO $$
DECLARE tbl TEXT;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['users','customers','accounts','transactions','leads','loans','loan_schedules','products']
  LOOP
    EXECUTE format('CREATE TRIGGER trg_%s_updated BEFORE UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION trg_set_updated_at()', tbl, tbl);
  END LOOP;
END;
$$;

-- ============================================================
-- VIEWS — common analytical queries
-- ============================================================

-- Active portfolio summary
CREATE OR REPLACE VIEW vw_loan_portfolio AS
SELECT
    l.loan_type,
    l.risk_grade,
    l.status,
    COUNT(*)                                AS count,
    SUM(l.outstanding_balance)              AS total_outstanding,
    AVG(l.interest_rate)                    AS avg_rate,
    AVG(l.pd_score)                         AS avg_pd,
    SUM(l.expected_loss)                    AS total_expected_loss,
    SUM(CASE WHEN l.dpd > 0 THEN 1 ELSE 0 END) AS delinquent_count,
    AVG(l.dpd)                              AS avg_dpd
FROM loans l
WHERE l.status IN ('active','disbursed')
GROUP BY l.loan_type, l.risk_grade, l.status;

-- Cohort retention — customers by acquisition month
CREATE OR REPLACE VIEW vw_customer_cohort AS
WITH cohort_base AS (
    SELECT
        c.id AS customer_id,
        DATE_TRUNC('month', c.created_at)::DATE AS cohort_month,
        DATE_TRUNC('month', t.created_at)::DATE AS activity_month
    FROM customers c
    JOIN accounts a ON a.customer_id = c.id
    JOIN transactions t ON t.account_id = a.id AND t.status = 'completed'
    WHERE c.deleted_at IS NULL
),
cohort_size AS (
    SELECT cohort_month, COUNT(DISTINCT customer_id) AS base_count
    FROM cohort_base GROUP BY cohort_month
),
cohort_activity AS (
    SELECT cohort_month, activity_month,
        COUNT(DISTINCT customer_id) AS active_count
    FROM cohort_base GROUP BY cohort_month, activity_month
)
SELECT
    ca.cohort_month,
    cs.base_count,
    ca.activity_month,
    ca.active_count,
    ROUND(ca.active_count::NUMERIC / cs.base_count * 100, 1) AS retention_pct,
    (DATE_PART('year', age(ca.activity_month, ca.cohort_month)) * 12 +
     DATE_PART('month', age(ca.activity_month, ca.cohort_month)))::INT AS month_offset
FROM cohort_activity ca
JOIN cohort_size cs USING (cohort_month)
ORDER BY ca.cohort_month, ca.activity_month;

-- Revenue trend (used by forecast)
CREATE OR REPLACE VIEW vw_monthly_revenue AS
SELECT
    DATE_TRUNC('month', t.created_at)::DATE AS month,
    SUM(t.amount)           AS gross_revenue,
    SUM(t.fee)              AS fee_revenue,
    SUM(l.origination_fee)  AS origination_revenue,
    COUNT(DISTINCT t.account_id) AS active_accounts,
    COUNT(*)                AS txn_count
FROM transactions t
LEFT JOIN loan_schedules ls ON ls.payment_txn_id = t.id
LEFT JOIN loans l ON ls.loan_id = l.id
WHERE t.status = 'completed'
  AND t.txn_type IN ('credit','fee','settlement')
GROUP BY DATE_TRUNC('month', t.created_at)
ORDER BY month;

-- Fraud heatmap by merchant category + channel
CREATE OR REPLACE VIEW vw_fraud_heatmap AS
SELECT
    merchant_category,
    channel,
    COUNT(*)                            AS txn_count,
    SUM(CASE WHEN fraud_status <> 'clean' THEN 1 ELSE 0 END) AS fraud_count,
    ROUND(AVG(fraud_score),2)           AS avg_fraud_score,
    SUM(CASE WHEN fraud_status <> 'clean' THEN amount ELSE 0 END) AS fraud_amount
FROM transactions
WHERE created_at >= NOW() - INTERVAL '90 days'
GROUP BY merchant_category, channel
ORDER BY fraud_count DESC;

-- ============================================================
-- SEED DATA (demo)
-- ============================================================
INSERT INTO users (full_name, email, password_hash, role, status, department) VALUES
('Admin Sistem',   'admin@fintech.id',   crypt('Admin@123', gen_salt('bf')), 'superadmin','active','IT'),
('Budi Analyst',   'budi@fintech.id',    crypt('Pass@123',  gen_salt('bf')), 'analyst',   'active','Risk'),
('Sari Sales',     'sari@fintech.id',    crypt('Pass@123',  gen_salt('bf')), 'sales',     'active','CRM'),
('Dewi Finance',   'dewi@fintech.id',    crypt('Pass@123',  gen_salt('bf')), 'finance',   'active','Finance');

-- ============================================================
-- GRANT (example — adjust per your role strategy)
-- ============================================================
-- CREATE ROLE app_api   LOGIN PASSWORD 'strong_password';
-- CREATE ROLE app_readonly LOGIN PASSWORD 'strong_password';
-- GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO app_api;
-- GRANT SELECT ON ALL TABLES IN SCHEMA public TO app_readonly;
-- REVOKE DELETE ON transactions, audit_logs FROM app_api;