 class AiRecommendationService
{
    public function generateAll(): void
    {
        $this->recommendLeadFollowups();
        $this->recommendRestocks();
        $this->recommendFraudReview();
        $this->detectChurnRisk();
    }
 
    // "Follow up Lead A" — overdue leads ranked by score
    private function recommendLeadFollowups(): void
    {
        $leads = DB::table('leads')
            ->where('status', 'not in', ['won','lost'])
            ->where(fn($q) =>
                $q->whereNull('next_followup_at')
                  ->orWhere('next_followup_at', '<=', now())
            )
            ->where('deleted_at', null)
            ->orderByDesc('score')
            ->limit(20)
            ->get();
 
        foreach ($leads as $lead) {
            $daysSince = $lead->last_contact_at
                ? now()->diffInDays($lead->last_contact_at) : 999;
 
            $confidence = match (true) {
                $lead->score >= 80 && $daysSince >= 3 => 0.95,
                $lead->score >= 60 && $daysSince >= 5 => 0.80,
                $daysSince >= 7                        => 0.65,
                default                                => 0.50,
            };
 
            if ($confidence < 0.50) continue;
 
            DB::table('ai_recommendations')->insert([
                'id'         => \Str::uuid(),
                'rec_type'   => 'followup_lead',
                'ref_type'   => 'lead',
                'ref_id'     => $lead->id,
                'title'      => "Follow up {$lead->full_name} (Score: {$lead->score})",
                'body'       => "Lead ini belum dihubungi {$daysSince} hari. Estimasi nilai: Rp " .
                                number_format($lead->estimated_value) .
                                ". Stage: {$lead->status}. Segera follow up untuk meningkatkan konversi.",
                'confidence' => $confidence,
                'priority'   => $lead->score >= 80 ? 'urgent' : ($lead->score >= 60 ? 'high' : 'medium'),
                'expires_at' => now()->addDays(2),
                'created_at' => now(),
            ]);
        }
    }
 
    // "Restock Produk X" — below reorder point
    private function recommendRestocks(): void
    {
        $products = DB::table('products')
            ->whereRaw('stock_qty <= reorder_point')
            ->where('is_active', true)
            ->get();
 
        foreach ($products as $product) {
            $urgency = $product->stock_qty == 0 ? 'critical' : ($product->stock_qty <= $product->reorder_point * 0.5 ? 'high' : 'medium');
            $confidence = $product->stock_qty == 0 ? 1.0 : 0.90;
 
            DB::table('ai_recommendations')->insert([
                'id'         => \Str::uuid(),
                'rec_type'   => 'restock_product',
                'ref_type'   => 'product',
                'ref_id'     => $product->id,
                'title'      => "Restock segera: {$product->name}",
                'body'       => "Stok {$product->name} ({$product->product_code}) tersisa {$product->stock_qty} unit, " .
                                "di bawah batas reorder {$product->reorder_point} unit. " .
                                "Disarankan pesan {$product->reorder_qty} unit.",
                'confidence' => $confidence,
                'priority'   => $urgency,
                'expires_at' => now()->addDay(),
                'created_at' => now(),
            ]);
        }
    }
 
    // Flag unreviewed high-severity fraud alerts
    private function recommendFraudReview(): void
    {
        $alerts = DB::table('fraud_alerts')
            ->whereNull('reviewed_at')
            ->whereIn('severity', ['high','critical'])
            ->where('triggered_at', '<=', now()->subHours(1))
            ->limit(10)
            ->get();
 
        foreach ($alerts as $alert) {
            DB::table('ai_recommendations')->insert([
                'id'         => \Str::uuid(),
                'rec_type'   => 'fraud_review',
                'ref_type'   => 'fraud_alert',
                'ref_id'     => $alert->id,
                'title'      => "Review Fraud Alert [{$alert->severity}]: {$alert->rule_code}",
                'body'       => "Alert fraud {$alert->severity} dengan skor {$alert->fraud_score} belum ditinjau. " .
                                "Aturan: {$alert->rule_name}. Segera review untuk mengurangi risiko kerugian.",
                'confidence' => $alert->fraud_score / 100,
                'priority'   => $alert->severity === 'critical' ? 'urgent' : 'high',
                'expires_at' => now()->addHours(4),
                'created_at' => now(),
            ]);
        }
    }
 
    // Churn risk — active loan customers with missed payments
    private function detectChurnRisk(): void
    {
        $atRisk = DB::table('customers as c')
            ->join('loans as l', 'l.customer_id', '=', 'c.id')
            ->where('l.status', 'active')
            ->where('l.dpd', '>', 0)
            ->where('l.dpd', '<=', 30)  // early warning
            ->select('c.id','c.full_name','l.dpd','l.outstanding_balance','l.loan_number')
            ->limit(10)
            ->get();
 
        foreach ($atRisk as $row) {
            DB::table('ai_recommendations')->insert([
                'id'         => \Str::uuid(),
                'rec_type'   => 'churn_risk',
                'ref_type'   => 'customer',
                'ref_id'     => $row->id,
                'title'      => "Risiko Gagal Bayar: {$row->full_name} (DPD {$row->dpd})",
                'body'       => "Nasabah {$row->full_name} memiliki {$row->dpd} hari keterlambatan pada pinjaman " .
                                "{$row->loan_number} (saldo: Rp " . number_format($row->outstanding_balance) . "). " .
                                "Lakukan outreach proaktif segera.",
                'confidence' => min(0.95, 0.40 + $row->dpd * 0.018),
                'priority'   => $row->dpd >= 14 ? 'urgent' : 'high',
                'expires_at' => now()->addDays(1),
                'created_at' => now(),
            ]);
        }
    }
}
 