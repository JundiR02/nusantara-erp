"""
Enterprise ERP & CRM — Python ML/Analytics Microservice
FastAPI + scikit-learn + pandas
Endpoints: /forecast, /credit-score, /fraud-predict, /cohort
"""

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field
from typing import Optional, List
import numpy as np
import pandas as pd
from datetime import date, datetime, timedelta
from scipy import stats
import warnings
warnings.filterwarnings('ignore')

app = FastAPI(title="NusantaraERP ML Service", version="2.0.0")

# ─────────────────────────────────────────────────────────────
# MODELS
# ─────────────────────────────────────────────────────────────
class RevenuePoint(BaseModel):
    month: str
    gross_revenue: float

class ForecastRequest(BaseModel):
    history: List[RevenuePoint]
    forecast_months: int = Field(default=3, ge=1, le=12)
    method: str = Field(default="ols", description="ols | holt | arima")

class CreditScoreRequest(BaseModel):
    monthly_income: float
    existing_obligations: float = 0
    requested_amount: float
    tenure_months: int
    slik_grade: int = Field(default=1, ge=1, le=5)
    credit_history_months: int = 0
    hard_inquiries_6m: int = 0
    active_credit_types: int = 0
    employment_type: str = "permanent"
    loan_type: str = "personal"
    collateral_value: Optional[float] = None

class FraudFeatures(BaseModel):
    amount: float
    hour: int
    is_weekend: bool
    channel: str
    velocity_1h: int
    velocity_24h: int
    distance_km: Optional[float] = None
    is_new_device: bool
    mcc_risk: float = 0.0
    zscore_amount: float = 0.0

# ─────────────────────────────────────────────────────────────
# REVENUE FORECAST
# ─────────────────────────────────────────────────────────────
@app.post("/forecast")
def forecast_revenue(req: ForecastRequest):
    """
    Multi-method revenue forecast:
    - OLS: simple linear regression
    - Holt: double exponential smoothing (handles trend)
    - ARIMA-lite: differencing + AR(1) (no heavy dependency)
    """
    y = np.array([p.gross_revenue for p in req.history])
    n = len(y)
    if n < 4:
        raise HTTPException(400, "Need at least 4 data points")

    x = np.arange(1, n + 1)

    if req.method == "ols":
        slope, intercept, r, p_val, se = stats.linregress(x, y)
        def predict(step): return intercept + slope * (n + step)
        # Residual RMSE for CI
        residuals = y - (intercept + slope * x)
        rmse = np.sqrt(np.mean(residuals**2))
        ci_multiplier = 1.96 * rmse

    elif req.method == "holt":
        # Holt's Double Exponential Smoothing
        alpha, beta = 0.4, 0.2
        level = np.zeros(n); trend = np.zeros(n)
        level[0] = y[0]; trend[0] = y[1] - y[0] if n > 1 else 0
        for t in range(1, n):
            level[t] = alpha * y[t] + (1 - alpha) * (level[t-1] + trend[t-1])
            trend[t] = beta * (level[t] - level[t-1]) + (1 - beta) * trend[t-1]
        def predict(step): return level[-1] + step * trend[-1]
        residuals = y - (level + trend)
        rmse = np.sqrt(np.mean(residuals[1:]**2))
        ci_multiplier = 1.96 * rmse

    else:  # arima-lite: AR(1) on differenced series
        dy = np.diff(y)
        if len(dy) < 2:
            slope, intercept, *_ = stats.linregress(x, y)
            def predict(step): return intercept + slope * (n + step)
            rmse = 0; ci_multiplier = 0
        else:
            ar_coef = np.corrcoef(dy[:-1], dy[1:])[0,1] if len(dy) > 1 else 0
            last_d = dy[-1]; last_y = y[-1]
            def predict(step):
                val = last_y
                d = last_d
                for _ in range(step):
                    d = ar_coef * d
                    val += d
                return val
            rmse = np.std(dy) * 1.5
            ci_multiplier = 1.96 * rmse

    # Build dates
    last_date = datetime.strptime(req.history[-1].month[:7], "%Y-%m")
    result_history = [
        {"month": p.month, "actual": p.gross_revenue, "is_forecast": False}
        for p in req.history
    ]
    forecasts = []
    for step in range(1, req.forecast_months + 1):
        fdate = (last_date + timedelta(days=32 * step)).replace(day=1)
        fval = max(0.0, float(predict(step)))
        ci_w = ci_multiplier * np.sqrt(step)  # widening CI
        forecasts.append({
            "month": fdate.strftime("%Y-%m-01"),
            "forecast": round(fval, 2),
            "ci_lower": round(max(0, fval - ci_w), 2),
            "ci_upper": round(fval + ci_w, 2),
            "is_forecast": True,
        })

    # Trend analysis
    slope_val, _, r_val, _, _ = stats.linregress(x, y)
    trend_pct = (slope_val / (np.mean(y) or 1)) * 100

    return {
        "method": req.method,
        "data": result_history + forecasts,
        "trend_monthly_pct": round(trend_pct, 2),
        "r_squared": round(r_val**2, 4),
        "rmse": round(rmse, 2),
        "model_version": "2.1.0",
    }

# ─────────────────────────────────────────────────────────────
# CREDIT SCORING
# ─────────────────────────────────────────────────────────────
@app.post("/credit-score")
def credit_score(req: CreditScoreRequest):
    """
    Logistic Regression-based credit scorecard
    Outputs: credit score (300-900), PD, LGD, EL, decision
    """
    # Feature engineering
    estimated_payment = _pmt(req.requested_amount, req.tenure_months, _rate_by_type(req.loan_type))
    dti = (req.existing_obligations + estimated_payment) / max(1, req.monthly_income)
    income_band = min(10, req.monthly_income / 5_000_000)  # normalized

    # Scorecard points (Weight of Evidence approach)
    components = {
        "payment_history": _score_slik(req.slik_grade),
        "debt_utilization": _score_dti(dti),
        "credit_age": _score_credit_age(req.credit_history_months),
        "new_credit": _score_inquiries(req.hard_inquiries_6m),
        "credit_mix": _score_credit_mix(req.active_credit_types),
        "income_stability": _score_employment(req.employment_type, income_band),
    }
    weights = [0.30, 0.28, 0.12, 0.10, 0.10, 0.10]
    raw = sum(v * w for v, w in zip(components.values(), weights))

    credit_score = int(np.clip(300 + raw * 6.0, 300, 900))
    pd_score = float(1 / (1 + np.exp((credit_score - 600) * 0.012)))
    lgd = {"mortgage": 0.25, "auto": 0.35, "business": 0.40}.get(req.loan_type, 0.55)
    el = req.requested_amount * pd_score * lgd

    grade = _grade(credit_score)
    rate = _rate(grade)

    # LTV for secured loans
    ltv = None
    if req.collateral_value and req.collateral_value > 0:
        ltv = req.requested_amount / req.collateral_value

    return {
        "credit_score": credit_score,
        "risk_grade": grade,
        "pd_score": round(pd_score, 5),
        "lgd_score": round(lgd, 5),
        "expected_loss": round(el, 2),
        "dti_ratio": round(dti, 4),
        "ltv_ratio": round(ltv, 4) if ltv else None,
        "recommended_rate": rate,
        "max_loan_amount": _max_loan(req.monthly_income, grade),
        "estimated_monthly_payment": round(estimated_payment, 2),
        "decision": _decision(credit_score, dti, req.slik_grade),
        "components": {k: round(v, 2) for k, v in components.items()},
        "scorecard_version": "3.2.1",
    }

def _pmt(p, n, r_annual):
    r = r_annual / 12
    if r == 0: return p / max(1, n)
    return p * r / (1 - (1 + r) ** -n)

def _rate_by_type(t): return {"mortgage": 0.075, "auto": 0.09}.get(t, 0.12)

def _score_slik(g): return {1: 100, 2: 55, 3: 25, 4: 5, 5: 0}.get(g, 75)
def _score_dti(d): return max(0, min(100, 100 - d * 200))
def _score_credit_age(m): return min(100, m * 0.7)
def _score_inquiries(i): return max(0, 100 - i * 20)
def _score_credit_mix(t): return min(100, t * 30)
def _score_employment(emp, income_band):
    base = {"permanent": 90, "contract": 60, "self_employed": 50, "freelance": 35}.get(emp, 40)
    return min(100, base + income_band * 1.5)

def _grade(s):
    if s >= 800: return "AAA"
    if s >= 720: return "AA"
    if s >= 660: return "A"
    if s >= 620: return "BBB"
    if s >= 580: return "BB"
    if s >= 540: return "B"
    if s >= 400: return "CCC"
    return "D"

def _rate(g):
    return {"AAA": 0.075,"AA": 0.085,"A": 0.099,"BBB": 0.115,"BB": 0.135,"B": 0.165,"CCC": 0.200,"D": 0.240}.get(g, 0.18)

def _max_loan(income, grade):
    m = {"AAA": 24,"AA": 24,"A": 18,"BBB": 18,"BB": 12,"B": 8}.get(grade, 0)
    return income * m

def _decision(score, dti, slik):
    if score < 400 or dti > 0.65 or slik >= 4:
        return {"verdict": "REJECT", "color": "red", "reason": "Di bawah threshold minimum"}
    if score < 560 or dti > 0.50:
        return {"verdict": "MANUAL_REVIEW", "color": "amber", "reason": "Perlu review manual analis kredit"}
    return {"verdict": "APPROVE", "color": "green", "reason": "Memenuhi semua kriteria kelayakan"}

# ─────────────────────────────────────────────────────────────
# FRAUD PREDICTION
# ─────────────────────────────────────────────────────────────
@app.post("/fraud-predict")
def fraud_predict(req: FraudFeatures):
    """
    Rule-based + feature scoring fraud predictor
    Returns composite score 0-100 and risk classification
    """
    scores = {}

    # Velocity features
    scores["velocity"] = min(100, req.velocity_1h * 15 + req.velocity_24h * 3)

    # Amount anomaly
    scores["amount_anomaly"] = min(100, req.zscore_amount * 20) if req.zscore_amount > 2 else 0

    # Time-of-day risk
    if 2 <= req.hour < 4:
        scores["time_risk"] = 40
    elif 0 <= req.hour < 6:
        scores["time_risk"] = 20
    else:
        scores["time_risk"] = 0

    # Geolocation
    if req.distance_km:
        hours_assumed = 0.5  # assume 30 min between txns
        speed = req.distance_km / hours_assumed
        if speed > 900: scores["geo"] = 95
        elif speed > 500: scores["geo"] = 70
        elif speed > 200: scores["geo"] = 35
        else: scores["geo"] = 0
    else:
        scores["geo"] = 0

    # Device & channel
    scores["device"] = 25 if req.is_new_device else 0

    # MCC risk
    scores["mcc"] = min(100, req.mcc_risk * 100)

    # Channel risk
    channel_risk = {"mobile": 0, "web": 5, "atm": 10, "api": 15, "partner": 20}
    scores["channel"] = channel_risk.get(req.channel, 10)

    # Amount absolute risk
    if req.amount > 50_000_000: scores["amount_abs"] = 40
    elif req.amount > 10_000_000: scores["amount_abs"] = 20
    else: scores["amount_abs"] = 0

    # Weighted composite
    weights = {"velocity": 0.25, "amount_anomaly": 0.20, "geo": 0.20, "time_risk": 0.10,
               "device": 0.10, "mcc": 0.08, "channel": 0.04, "amount_abs": 0.03}
    composite = sum(scores.get(k, 0) * w for k, w in weights.items())

    # Risk classification
    if composite >= 85: risk_level = "critical"; action = "BLOCK"
    elif composite >= 65: risk_level = "high"; action = "CHALLENGE"
    elif composite >= 45: risk_level = "medium"; action = "MONITOR"
    else: risk_level = "low"; action = "ALLOW"

    return {
        "composite_score": round(composite, 2),
        "risk_level": risk_level,
        "recommended_action": action,
        "rule_scores": {k: round(v, 2) for k, v in scores.items()},
        "should_block": composite >= 85,
        "should_flag": composite >= 45,
        "model_version": "2.1.0",
    }

# ─────────────────────────────────────────────────────────────
# COHORT ANALYSIS
# ─────────────────────────────────────────────────────────────
@app.post("/cohort-analysis")
def cohort_analysis(data: dict):
    """
    Build cohort retention table from raw transaction data
    Input: list of {customer_id, acquired_month, active_month}
    """
    df = pd.DataFrame(data["records"])
    if df.empty:
        return {"error": "No data"}

    df["cohort_month"] = pd.to_datetime(df["acquired_month"])
    df["active_month"]  = pd.to_datetime(df["active_month"])
    df["offset"] = ((df["active_month"].dt.year - df["cohort_month"].dt.year) * 12 +
                    (df["active_month"].dt.month - df["cohort_month"].dt.month))

    cohort_size = df[df["offset"] == 0].groupby("cohort_month")["customer_id"].nunique()
    cohort_matrix = df.groupby(["cohort_month","offset"])["customer_id"].nunique().reset_index()
    cohort_matrix = cohort_matrix.merge(cohort_size.rename("base"), on="cohort_month")
    cohort_matrix["retention_pct"] = (cohort_matrix["customer_id"] / cohort_matrix["base"] * 100).round(1)

    result = {}
    for _, row in cohort_matrix.iterrows():
        key = row["cohort_month"].strftime("%Y-%m")
        if key not in result:
            result[key] = {"base": int(row["base"]), "months": {}}
        result[key]["months"][int(row["offset"])] = float(row["retention_pct"])

    return {"cohorts": result, "max_offset": int(cohort_matrix["offset"].max())}

if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host="0.0.0.0", port=8001)