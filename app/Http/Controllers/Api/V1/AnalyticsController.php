class AnalyticsController extends Controller
{
    public function __construct(private AnalyticsService $analytics) {}
 
    public function revenue(): JsonResponse
    {
        $months = request()->integer('months', 12);
        return response()->json($this->analytics->monthlyRevenue($months));
    }
 
    public function cohort(): JsonResponse
    {
        return response()->json($this->analytics->cohortRetention());
    }
 
    public function forecast(): JsonResponse
    {
        $steps = request()->integer('months', 3);
        return response()->json($this->analytics->forecastRevenue($steps));
    }
 
    public function fraudHeatmap(): JsonResponse
    {
        $data = DB::table('vw_fraud_heatmap')->get();
        return response()->json($data);
    }
 
    public function kpis(): JsonResponse
    {
        $kpis = Cache::remember('dashboard_kpis', 300, function () {
            return [
                'revenue_mtd'     => DB::table('vw_monthly_revenue')
                    ->where('month', now()->startOfMonth())
                    ->value('gross_revenue') ?? 0,
                'active_loans'    => DB::table('loans')->where('status','active')->count(),
                'fraud_alerts_24h'=> DB::table('fraud_alerts')
                    ->where('triggered_at', '>=', now()->subDay())
                    ->count(),
                'avg_credit_score'=> DB::table('customers')
                    ->whereNotNull('credit_score')->avg('credit_score'),
                'leads_pipeline'  => DB::table('leads')
                    ->where('deleted_at', null)
                    ->whereNotIn('status', ['won','lost'])
                    ->selectRaw('status, COUNT(*) as cnt, SUM(estimated_value) as value')
                    ->groupBy('status')
                    ->get(),
            ];
        });
        return response()->json($kpis);
    }
}
 