 Route::prefix('v1')->middleware('auth:sanctum')->group(function () {
     Route::apiResource('transactions', TransactionController::class);
     Route::post('transactions/{id}/flag', [TransactionController::class, 'flag']);
     Route::apiResource('loans', LoanController::class);
     Route::post('loans/{id}/score', [LoanController::class, 'score']);
     Route::apiResource('leads', LeadController::class);
     Route::post('leads/{id}/activity', [LeadController::class, 'addActivity']);
     Route::get('analytics/revenue', [AnalyticsController::class, 'revenue']);
     Route::get('analytics/cohort', [AnalyticsController::class, 'cohort']);
     Route::get('analytics/forecast', [AnalyticsController::class, 'forecast']);
     Route::get('ai/recommendations', [AiController::class, 'recommendations']);
     Route::post('ai/chat', [AiController::class, 'chat']);
});