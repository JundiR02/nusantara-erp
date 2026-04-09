class TransactionController extends Controller
{
    public function __construct(
        private FraudDetectionService $fraud,
        private AnalyticsService $analytics
    ) {}
 
    public function store(Request $request): JsonResponse
    {
        $validated = $request->validate([
            'account_id'   => 'required|uuid|exists:accounts,id',
            'txn_type'     => 'required|in:debit,credit,transfer,fee',
            'amount'       => 'required|numeric|min:0.01',
            'channel'      => 'required|string',
            'device_id'    => 'nullable|string',
            'ip_address'   => 'nullable|ip',
            'location_lat' => 'nullable|numeric|between:-90,90',
            'location_lng' => 'nullable|numeric|between:-180,180',
            'merchant_category' => 'nullable|string|size:4',
            'description'  => 'nullable|string|max:500',
        ]);
 
        return DB::transaction(function () use ($validated) {
            // 1. Lock account row
            $account = DB::table('accounts')
                ->where('id', $validated['account_id'])
                ->lockForUpdate()
                ->first();
 
            if (!$account || $account->status !== 'active') {
                return response()->json(['error' => 'Akun tidak aktif'], 422);
            }
 
            $balanceBefore = (float) $account->balance;
            $balanceAfter  = $validated['txn_type'] === 'debit'
                ? $balanceBefore - $validated['amount']
                : $balanceBefore + $validated['amount'];
 
            if ($balanceAfter < 0 && !in_array($account->account_type, ['checking'])) {
                return response()->json(['error' => 'Saldo tidak mencukupi'], 422);
            }
 
            // 2. Create transaction
            $txn = Transaction::create([
                ...$validated,
                'txn_ref'        => 'TXN-' . strtoupper(\Str::random(12)),
                'balance_before' => $balanceBefore,
                'balance_after'  => $balanceAfter,
                'status'         => 'pending',
                'fraud_status'   => 'clean',
                'initiated_by'   => auth()->id(),
            ]);
 
            // 3. Run fraud detection
            $fraudResult = $this->fraud->evaluate($txn);
            $txn->update([
                'fraud_score'  => $fraudResult['composite_score'],
                'fraud_status' => $fraudResult['fraud_status'],
                'status'       => $fraudResult['auto_block'] ? 'failed' : 'completed',
            ]);
 
            if (!empty($fraudResult['triggered_rules'])) {
                $this->fraud->saveAlert($txn, $fraudResult);
            }
 
            // 4. Update account balance (only if not blocked)
            if (!$fraudResult['auto_block']) {
                DB::table('accounts')->where('id', $account->id)->update([
                    'balance'     => $balanceAfter,
                    'last_txn_at' => now(),
                ]);
            }
 
            return response()->json([
                'transaction' => $txn,
                'fraud_check' => [
                    'score'      => $fraudResult['composite_score'],
                    'status'     => $fraudResult['fraud_status'],
                    'auto_block' => $fraudResult['auto_block'],
                ],
            ], 201);
        });
    }
}
 