class LoanController extends Controller
{
    public function __construct(private CreditScoringService $creditScoring) {}
 
    public function score(Request $request, string $id): JsonResponse
    {
        $loan = Loan::with('customer')->findOrFail($id);
 
        $scoreInput = [
            'monthly_income'                => (float) $loan->customer->monthly_income,
            'existing_monthly_obligations'  => $request->float('existing_obligations', 0),
            'estimated_monthly_payment'     => $loan->monthly_installment ?? $this->estimatePayment($loan),
            'slik_grade'                    => $request->integer('slik_grade', 1),
            'credit_history_months'         => $request->integer('credit_history_months', 0),
            'hard_inquiries_6months'        => $request->integer('inquiries', 0),
            'active_credit_types'           => $request->array('credit_types', []),
            'requested_amount'              => (float) $loan->principal,
            'loan_type'                     => $loan->loan_type,
        ];
 
        $result = $this->creditScoring->score($scoreInput);
 
        $loan->update([
            'credit_score_at_application' => $result['credit_score'],
            'risk_grade'  => $result['risk_grade'],
            'pd_score'    => $result['pd_score'],
            'lgd_score'   => $result['lgd_score'],
            'expected_loss' => $result['expected_loss'],
            'dti_ratio'   => ($scoreInput['existing_monthly_obligations'] + $scoreInput['estimated_monthly_payment'])
                             / max(1, $scoreInput['monthly_income']),
        ]);
 
        return response()->json($result);
    }
 
    private function estimatePayment(object $loan): float
    {
        // PMT formula: P * r / (1 - (1+r)^-n)
        $r = $loan->interest_rate / 12;
        $n = $loan->tenure_months;
        $p = $loan->principal;
        if ($r == 0) return $p / $n;
        return $p * $r / (1 - pow(1 + $r, -$n));
    }
}
 