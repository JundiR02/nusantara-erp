class AnalyticsService
{
    // Monthly revenue directly from DB view
    public function monthlyRevenue(int $months = 12): array
    {
        return DB::table('vw_monthly_revenue')
            ->where('month', '>=', now()->subMonths($months)->startOfMonth())
            ->orderBy('month')
            ->get()
            ->map(fn($r) => [
                'month'          => $r->month,
                'gross_revenue'  => (float) $r->gross_revenue,
                'fee_revenue'    => (float) $r->fee_revenue,
                'txn_count'      => (int) $r->txn_count,
                'active_accounts'=> (int) $r->active_accounts,
            ])
            ->toArray();
    }
 
    // Cohort retention from materialized DB view
    public function cohortRetention(): array
    {
        return DB::table('vw_customer_cohort')
            ->where('cohort_month', '>=', now()->subMonths(6)->startOfMonth())
            ->where('month_offset', '<=', 5)
            ->orderBy('cohort_month')
            ->orderBy('month_offset')
            ->get()
            ->toArray();
    }
 
    // Simple Linear Regression Forecast (n-step ahead)
    public function forecastRevenue(int $forecastMonths = 3): array
    {
        $history = $this->monthlyRevenue(18);
        if (count($history) < 6) return [];
 
        $n      = count($history);
        $xVals  = range(1, $n);
        $yVals  = array_column($history, 'gross_revenue');
 
        // OLS: y = a + b*x
        $xMean  = array_sum($xVals) / $n;
        $yMean  = array_sum($yVals) / $n;
 
        $ssXY   = 0; $ssXX = 0;
        for ($i = 0; $i < $n; $i++) {
            $ssXY += ($xVals[$i] - $xMean) * ($yVals[$i] - $yMean);
            $ssXX += ($xVals[$i] - $xMean) ** 2;
        }
        $b = $ssXX != 0 ? $ssXY / $ssXX : 0;
        $a = $yMean - $b * $xMean;
 
        // Residual std dev for confidence interval
        $residuals  = array_map(fn($x,$y) => $y - ($a + $b*$x), $xVals, $yVals);
        $mse        = array_sum(array_map(fn($r) => $r**2, $residuals)) / max(1, $n - 2);
        $rmse       = sqrt($mse);
 
        $lastDate = new \DateTime($history[$n-1]['month']);
        $forecasts = [];
        for ($step = 1; $step <= $forecastMonths; $step++) {
            $x    = $n + $step;
            $yHat = $a + $b * $x;
            $ci   = 1.96 * $rmse * sqrt(1 + 1/$n + ($x - $xMean)**2 / $ssXX);
            $lastDate->modify('+1 month');
            $forecasts[] = [
                'month'    => $lastDate->format('Y-m-01'),
                'forecast' => round(max(0, $yHat), 2),
                'ci_lower' => round(max(0, $yHat - $ci), 2),
                'ci_upper' => round($yHat + $ci, 2),
                'is_forecast' => true,
            ];
        }
        return array_merge(
            array_map(fn($r) => array_merge($r, ['is_forecast' => false]), $history),
            $forecasts
        );
    }
}
 
