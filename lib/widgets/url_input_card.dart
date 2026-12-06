import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/link_detector.dart';
import '../theme/app_theme.dart';

class UrlInputCard extends StatelessWidget {
  final TextEditingController controller;
  final bool isLoading;
  final VoidCallback onAnalyze;
  final VoidCallback onClear;
  final Function(String) onUrlPasted;

  const UrlInputCard({
    super.key,
    required this.controller,
    required this.isLoading,
    required this.onAnalyze,
    required this.onClear,
    required this.onUrlPasted,
  });

  Future<void> _handlePaste() async {
    final clipboardData = await Clipboard.getData(Clipboard.kTextPlain);
    final text = clipboardData?.text?.trim() ?? '';
    if (text.isNotEmpty) {
      controller.text = text;
      onUrlPasted(text);
      if (LinkDetector.detect(text) != null) {
        onAnalyze();
      }
    }
  }

  /// Бейдж под полем ввода: какой сервис распознан во вставленной ссылке.
  Widget _buildSourceBadge() {
    final text = controller.text.trim();
    if (text.isEmpty) return const SizedBox.shrink();

    final source = LinkDetector.detect(text);
    final IconData icon;
    final String label;
    final Color color;
    if (source != null) {
      icon = LinkDetector.icon(source);
      label = 'Распознано: видео ${LinkDetector.label(source)}';
      color = LinkDetector.color(source);
    } else {
      icon = Icons.help_outline_rounded;
      label = 'Ссылка не распознана (YouTube, VK, TikTok, Instagram, Facebook)';
      color = AppColors.textTertiary;
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.link_rounded,
                  color: AppColors.primary,
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Text(
                  'Ссылка на видео:',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: isLoading ? null : _handlePaste,
                  icon: const Icon(Icons.content_paste_rounded, size: 16),
                  label: const Text('Вставить'),
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.accentBlue,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: controller,
              enabled: !isLoading,
              style: const TextStyle(
                fontSize: 14,
                color: AppColors.textPrimary,
              ),
              decoration: InputDecoration(
                hintText: 'Ссылка: YouTube, VK, TikTok, Instagram, Facebook',
                hintStyle: const TextStyle(
                  color: AppColors.textTertiary,
                  fontSize: 13,
                ),
                filled: true,
                fillColor: AppColors.inputBackground,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.inputBorder),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.inputBorder),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.inputBorderFocused, width: 1.5),
                ),
                suffixIcon: controller.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: onClear,
                        color: AppColors.textSecondary,
                      )
                    : null,
              ),
              onChanged: (val) {
                onUrlPasted(val);
              },
              onSubmitted: (_) {
                if (!isLoading && controller.text.isNotEmpty) {
                  onAnalyze();
                }
              },
            ),
            _buildSourceBadge(),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: isLoading || controller.text.trim().isEmpty ? null : onAnalyze,
                icon: isLoading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.search_rounded, size: 18),
                label: Text(
                  isLoading ? 'Анализ видео...' : 'Анализировать видео',
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  disabledBackgroundColor: AppColors.primary.withValues(alpha: 0.35),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
