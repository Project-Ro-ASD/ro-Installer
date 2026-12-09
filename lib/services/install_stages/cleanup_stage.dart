import 'manual_v2_execution.dart';
import 'selinux_relabel.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// AŞAMA 9: Temizlik (Cleanup)
///
/// Önce SELinux etiketlerini yazar (hedefe yapılan son yazma), ardından
/// tüm bağlama noktalarını kaldırır
/// ve sistemi yeniden başlatmaya hazır hale getirir.
class CleanupStage {
  const CleanupStage();

  Future<StageResult> execute(StageContext ctx) async {
    ctx.log('════════════════════════════════════════════');
    ctx.log('[AŞAMA 9] Temizlik Başlatılıyor');
    ctx.log('════════════════════════════════════════════');

    ctx.progress(
      0.98,
      'stage_progress_cleanup_relabel',
      'SELinux etiketleri yazılıyor; bu birkaç dakika sürebilir...',
    );
    // Stage 8 only reads; nothing writes into the target after this.
    final relabel = await relabelTarget(ctx);

    ctx.progress(
      0.98,
      'stage_progress_cleanup_unmount',
      'Sistem dosyaları korunuyor ve unmount işlemi başlatılıyor...',
    );

    final report = await ctx.mountSession?.cleanup();
    if (report == null || !report.success) {
      return StageResult.fail(
        'Kurulum oturumu bağlantıları güvenli biçimde kapatılamadı.',
      );
    }
    // Phase 2a / F: the LUKS mappers stage 4 opened, once nothing is mounted.
    if (!await closeOpenLuksMappers(ctx)) {
      return StageResult.fail('Şifreli aygıtlar kapatılamadı.');
    }

    if (relabel == null) {
      return StageResult.fail(
        'SELinux etiketleri yazılamadı ve autorelabel işareti oluşturulamadı.',
      );
    }

    ctx.log('[AŞAMA 9] Temizlik tamamlandı. Sistem yeniden başlatmaya hazır.');
    return StageResult.ok(
      ctx.t('stage_result_cleanup_done', 'Temizlik tamamlandı.'),
    );
  }
}
