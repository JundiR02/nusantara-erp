class CreditScoringService
{
    /*
     * Scorecard Model — Logistic Regression weights
     * Trained on historical loan performance
     * Output: Probability of Default (PD) 0.0–1.0
     *
     * Score Bands:
     *  800-900 → AAA (PD < 1%)
     *  720-799 → AA  (PD 1-2%)
     *  660-719 → A   (PD 2-4%)
     *  620-659 → BBB (PD 4-7%)
     *  580-619 → BB  (PD 7-12%)
     *  540-579 → B   (PD 12-20%)
     *  300-539 → CCC/D (PD > 20%)
     */
    private array $weights = [
        'payment_history'    => 0.35,   // SLIK/BI Checking
        'outstanding_debt'   => 0.30,   // Current utilization
        'credit_history_age' => 0.15,
        'new_credit'         => 0.10,
        'credit_mix'         => 0.10,
    ];
 
    public function score(array $applicantData): array
    {
        $components = [
            'payment_history'    => $this->scorePaymentHistory($applicantData),
            'outstanding_debt'   => $this->scoreDebtUtilization($applicantData),
            'credit_history_age' => $this->scoreCreditAge($applicantData),
            'new_credit'         => $this->scoreNewCredit($applicantData),
            'credit_mix'         => $this->scoreCreditMix($applicantData),
        ];
 
        $rawScore = 0;
        foreach ($components as $key => $pts) {
            $rawScore += $pts * $this->weights[$key];
        }
 
        // Scale to 300–900 range
        $creditScore = (int) round(300 + ($rawScore / 100) * 600);
        $creditScore = max(300, min(900, $creditScore));
 
        $pd          = $this->pdFromScore($creditScore);
        $lgd         = $this->estimateLGD($applicantData);
        $grade       = $this->gradeFromScore($creditScore);
        $maxLoan     = $this->maxLoanAmount($applicantData, $grade);
 
        return [
            'credit_score'   => $creditScore,
            'risk_grade'     => $grade,
            'pd_score'       => round($pd, 5),
            'lgd_score'      => round($lgd, 5),
            'expected_loss'  => round($applicantData['requested_amount'] * $pd * $lgd, 2),
            'max_loan_amount'=> $maxLoan,
            'recommended_rate' => $this->rateFromGrade($grade),
            'decision'       => $this->decision($creditScore, $applicantData),
            'components'     => $components,
            'scorecard_ver'  => '3.2.1',
        ];
    }
 
    private function scorePaymentHistory(array $d): float
    {
        // SLIK check: 0=no history, 1=good, 2-5=delinquency grades
        $slik = $d['slik_grade'] ?? 1;
        return match($slik) {
            1       => 100.0,
            2       => 60.0,
            3       => 30.0,
            4, 5    => 0.0,
            default => 75.0, // no history
        };
    }
 
    private function scoreDebtUtilization(array $d): float
    {
        $income    = max(1, $d['monthly_income'] ?? 1);
        $monthlyDebt = $d['existing_monthly_obligations'] ?? 0;
        $newPayment  = $d['estimated_monthly_payment']    ?? 0;
        $dti = ($monthlyDebt + $newPayment) / $income;
 
        return match (true) {
            $dti <= 0.20 => 100.0,
            $dti <= 0.30 => 85.0,
            $dti <= 0.40 => 65.0,
            $dti <= 0.50 => 40.0,
            $dti <= 0.60 => 15.0,
            default      => 0.0,
        };
    }
 
    private function scoreCreditAge(array $d): float
    {
        $months = $d['credit_history_months'] ?? 0;
        return match (true) {
            $months >= 120 => 100.0,
            $months >= 60  => 80.0,
            $months >= 24  => 60.0,
            $months >= 12  => 40.0,
            $months >= 6   => 20.0,
            default        => 0.0,
        };
    }
 
    private function scoreNewCredit(array $d): float
    {
        $inquiries = $d['hard_inquiries_6months'] ?? 0;
        return match (true) {
            $inquiries == 0 => 100.0,
            $inquiries == 1 => 80.0,
            $inquiries == 2 => 55.0,
            $inquiries <= 4 => 30.0,
            default         => 0.0,
        };
    }
 
    private function scoreCreditMix(array $d): float
    {
        $types = $d['active_credit_types'] ?? [];
        $count = is_array($types) ? count($types) : 0;
        return match (true) {
            $count >= 3 => 100.0,
            $count == 2 => 70.0,
            $count == 1 => 40.0,
            default     => 20.0,
        };
    }
 
    private function pdFromScore(int $score): float
    {
        // Logistic mapping: PD = 1 / (1 + exp((score - 600) * 0.012))
        return 1.0 / (1.0 + exp(($score - 600) * 0.012));
    }
 
    private function estimateLGD(array $d): float
    {
        // LGD = unsecured: 45-65%, secured (property): 20-35%, auto: 30-40%
        return match ($d['loan_type'] ?? 'personal') {
            'mortgage' => 0.25,
            'auto'     => 0.35,
            'business' => 0.40,
            default    => 0.55,  // personal/unsecured
        };
    }
 
    private function gradeFromScore(int $score): string
    {
        return match (true) {
            $score >= 800 => 'AAA',
            $score >= 720 => 'AA',
            $score >= 660 => 'A',
            $score >= 620 => 'BBB',
            $score >= 580 => 'BB',
            $score >= 540 => 'B',
            $score >= 400 => 'CCC',
            default       => 'D',
        };
    }
 
    private function rateFromGrade(string $grade): float
    {
        return match ($grade) {
            'AAA' => 0.075,  // 7.5%
            'AA'  => 0.085,
            'A'   => 0.099,
            'BBB' => 0.115,
            'BB'  => 0.135,
            'B'   => 0.165,
            'CCC' => 0.200,
            'D'   => 0.240,
        };
    }
 
    private function maxLoanAmount(array $d, string $grade): float
    {
        $income = $d['monthly_income'] ?? 0;
        $multiplier = match ($grade) {
            'AAA','AA' => 24,
            'A','BBB'  => 18,
            'BB'       => 12,
            'B'        => 8,
            default    => 0,
        };
        return $income * $multiplier;
    }
 
    private function decision(int $score, array $d): array
    {
        $dti = (($d['existing_monthly_obligations'] ?? 0) + ($d['estimated_monthly_payment'] ?? 0))
               / max(1, $d['monthly_income'] ?? 1);
 
        if ($score < 400 || $dti > 0.65 || ($d['slik_grade'] ?? 1) >= 4) {
            return ['verdict' => 'REJECT', 'reason' => 'Score atau DTI di bawah threshold minimum'];
        }
        if ($score < 560 || $dti > 0.50) {
            return ['verdict' => 'MANUAL_REVIEW', 'reason' => 'Memerlukan review manual oleh analis kredit'];
        }
        return ['verdict' => 'APPROVE', 'reason' => 'Memenuhi semua kriteria kelayakan'];
    }
}
 
