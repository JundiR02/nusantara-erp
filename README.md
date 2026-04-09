# Nusantara ERP & CRM System

Enterprise-grade ERP & CRM backend system with Fraud Detection and Credit Scoring.

##  Tech Stack
- Laravel 11 (Backend API)
- PostgreSQL (Database)
- FastAPI (ML Microservice)
- Python (scikit-learn, pandas)

##  Features
- Fraud Detection Engine (rule-based + scoring)
- Credit Scoring System (PD, LGD, Expected Loss)
- Revenue Forecasting (OLS / Holt / ARIMA-lite)
- AI Recommendation Engine (lead, fraud, churn)

##  Architecture
- Laravel handles API & business logic
- Python FastAPI handles ML predictions
- PostgreSQL as main database

##  Setup
```bash
composer install
cp .env.example .env
php artisan key:generate
php artisan migrate

## ML Service
cd ml-service
pip install -r requirements.txt
uvicorn main:app --reload --port 8001

## Author

Muhammad Jundi Robbani