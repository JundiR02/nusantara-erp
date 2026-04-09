namespace App\Services;
 
use App\Models\Transaction;
use App\Models\FraudAlert;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Cache;
 
class FraudDetectionService
{
    // Fraud rules registry — each rule returns score 0-100
    private array $rules = [
        'VEL-001' => 'velocityCheck',       // too many txns in short window
        'GEO-001' => 'geolocationCheck',    // impossible travel speed
        'AMT-001' => 'unusualAmountCheck',  // amount anomaly (>3σ from mean)
        'TIME-001'=> 'oddHourCheck',        // transaction at 2-4 AM
        'DEV-001' => 'newDeviceCheck',      // first-seen device
        'MCC-001' => 'highRiskMerchant',    // gambling, crypto exchanges
        'NET-001' => 'torVpnCheck',         // known TOR/VPN IP
        'PAT-001' => 'roundAmountPattern',  // repeated round amounts
    ];
 
    public function evaluate(Transaction $txn): array
    {
        $scores = [];
        $triggered = [];
 
        foreach ($this->rules as $code => $method) {
            $score = $this->$method($txn);
            $scores[$code] = $score;
            if ($score >= 40) {
                $triggered[] = ['code' => $code, 'score' => $score];
            }
        }
 
        $compositeScore = $this->computeCompositeScore($scores);
        $fraudStatus    = $this->classifyStatus($compositeScore);
 
        return [
            'composite_score' => $compositeScore,
            'fraud_status'    => $fraudStatus,
            'triggered_rules' => $triggered,
            'rule_scores'     => $scores,
            'auto_block'      => $compositeScore >= 85,
        ];
    }
 
    // Rule: Velocity — more than 5 transactions in 10 minutes
    private function velocityCheck(Transaction $txn): float
    {
        $count = DB::table('transactions')
            ->where('account_id', $txn->account_id)
            ->where('created_at', '>=', now()->subMinutes(10))
            ->where('status', '!=', 'failed')
            ->count();
 
        return match (true) {
            $count > 15 => 90.0,
            $count > 10 => 75.0,
            $count > 5  => 55.0,
            $count > 3  => 30.0,
            default     => 0.0,
        };
    }
 
    // Rule: Geolocation — impossible travel (>900 km/h between txns)
    private function geolocationCheck(Transaction $txn): float
    {
        if (!$txn->location_lat || !$txn->location_lng) return 0.0;
 
        $lastTxn = DB::table('transactions')
            ->where('account_id', $txn->account_id)
            ->where('id', '!=', $txn->id)
            ->whereNotNull('location_lat')
            ->where('status', 'completed')
            ->orderByDesc('created_at')
            ->first();
 
        if (!$lastTxn || !$lastTxn->location_lat) return 0.0;
 
        $distanceKm = $this->haversine(
            $lastTxn->location_lat, $lastTxn->location_lng,
            $txn->location_lat, $txn->location_lng
        );
 
        $hours = max(0.01, $txn->created_at->diffInMinutes($lastTxn->created_at) / 60);
        $speedKph = $distanceKm / $hours;
 
        return match (true) {
            $speedKph > 900  => 95.0,  // impossible without teleportation
            $speedKph > 500  => 75.0,  // only possible on plane
            $speedKph > 200  => 40.0,  // very fast travel
            default          => 0.0,
        };
    }
 
    // Rule: Unusual amount — Z-score > 3 sigma from 90-day mean
    private function unusualAmountCheck(Transaction $txn): float
    {
        $stats = Cache::remember("acct_stats_{$txn->account_id}", 3600, fn() =>
            DB::table('transactions')
                ->where('account_id', $txn->account_id)
                ->where('created_at', '>=', now()->subDays(90))
                ->where('status', 'completed')
                ->selectRaw('AVG(amount) as mean, STDDEV(amount) as stddev, COUNT(*) as cnt')
                ->first()
        );
 
        if (!$stats || $stats->cnt < 5 || !$stats->stddev || $stats->stddev == 0) return 0.0;
 
        $zScore = abs($txn->amount - $stats->mean) / $stats->stddev;
 
        return match (true) {
            $zScore > 5 => 85.0,
            $zScore > 4 => 65.0,
            $zScore > 3 => 45.0,
            default     => 0.0,
        };
    }
 
    // Rule: Odd hour transaction (02:00–04:00)
    private function oddHourCheck(Transaction $txn): float
    {
        $hour = $txn->created_at->hour;
        return ($hour >= 2 && $hour < 4) ? 35.0 : 0.0;
    }
 
    // Rule: New/unknown device
    private function newDeviceCheck(Transaction $txn): float
    {
        if (!$txn->device_id) return 0.0;
 
        $seen = DB::table('transactions')
            ->where('account_id', $txn->account_id)
            ->where('device_id', $txn->device_id)
            ->where('id', '!=', $txn->id)
            ->where('created_at', '<=', $txn->created_at)
            ->exists();
 
        return $seen ? 0.0 : 25.0;
    }
 
    // Rule: High-risk MCC (gambling 7995, crypto 6051, adult 5967)
    private function highRiskMerchant(Transaction $txn): float
    {
        $highRisk = ['7995', '6051', '5967', '7273', '9999'];
        return in_array($txn->merchant_category, $highRisk) ? 50.0 : 0.0;
    }
 
    // Rule: Known TOR/VPN IP (in real system: check against threat intel DB)
    private function torVpnCheck(Transaction $txn): float
    {
        if (!$txn->ip_address) return 0.0;
        // Simplified — real impl would query threat intelligence API
        $knownTorRanges = ['10.10.', '192.168.99.'];
        foreach ($knownTorRanges as $range) {
            if (str_starts_with($txn->ip_address, $range)) return 70.0;
        }
        return 0.0;
    }
 
    // Rule: Round-amount pattern (structuring / money laundering)
    private function roundAmountPattern(Transaction $txn): float
    {
        if (fmod($txn->amount, 1000000) === 0.0 && $txn->amount >= 5000000) {
            $roundTxns = DB::table('transactions')
                ->where('account_id', $txn->account_id)
                ->where('created_at', '>=', now()->subDays(7))
                ->whereRaw('MOD(amount, 1000000) = 0')
                ->count();
            return $roundTxns >= 3 ? 60.0 : 20.0;
        }
        return 0.0;
    }
 
    // Weighted composite score
    private function computeCompositeScore(array $scores): float
    {
        $weights = [
            'VEL-001' => 0.25, 'GEO-001' => 0.20, 'AMT-001' => 0.20,
            'TIME-001'=> 0.05, 'DEV-001' => 0.10, 'MCC-001' => 0.10,
            'NET-001' => 0.05, 'PAT-001' => 0.05,
        ];
        $total = 0.0;
        foreach ($weights as $code => $w) {
            $total += ($scores[$code] ?? 0) * $w;
        }
        return min(100.0, round($total, 2));
    }
 
    private function classifyStatus(float $score): string
    {
        return match (true) {
            $score >= 85 => 'flagged',
            $score >= 60 => 'suspicious',
            default      => 'clean',
        };
    }
 
    private function haversine(float $lat1, float $lng1, float $lat2, float $lng2): float
    {
        $R = 6371;
        $dLat = deg2rad($lat2 - $lat1);
        $dLng = deg2rad($lng2 - $lng1);
        $a = sin($dLat/2)**2 + cos(deg2rad($lat1)) * cos(deg2rad($lat2)) * sin($dLng/2)**2;
        return $R * 2 * atan2(sqrt($a), sqrt(1 - $a));
    }
 
    public function saveAlert(Transaction $txn, array $result): void
    {
        foreach ($result['triggered_rules'] as $rule) {
            FraudAlert::create([
                'transaction_id' => $txn->id,
                'account_id'     => $txn->account_id,
                'customer_id'    => $txn->account->customer_id,
                'rule_code'      => $rule['code'],
                'rule_name'      => $this->rules[$rule['code']] ?? $rule['code'],
                'severity'       => $this->severityFromScore($rule['score']),
                'fraud_score'    => $rule['score'],
                'is_auto_blocked'=> $result['auto_block'],
                'model_version'  => '2.1.0',
                'feature_vector' => json_encode([
                    'amount'  => $txn->amount,
                    'channel' => $txn->channel,
                    'hour'    => now()->hour,
                    'mcc'     => $txn->merchant_category,
                ]),
            ]);
        }
    }
 
    private function severityFromScore(float $score): string
    {
        return match(true) {
            $score >= 85 => 'critical',
            $score >= 70 => 'high',
            $score >= 50 => 'medium',
            default      => 'low',
        };
    }
}
