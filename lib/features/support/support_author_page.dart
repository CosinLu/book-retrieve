import 'dart:io';

import 'package:flutter/material.dart';

/// 支持作者页面。
///
/// 仅用于展示打赏二维码，不打断任何功能。
/// 文案克制、干净，不诱导付费解锁。
class SupportAuthorPage extends StatelessWidget {
  const SupportAuthorPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('支持作者')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const SizedBox(height: 8),
            const Text(
              '如果此工具对您有所帮助，您可以通过打赏表达对作品的肯定。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 15, height: 1.6),
            ),
            const SizedBox(height: 12),
            const Text(
              '打赏不会解锁额外功能，也不会影响您的正常使用，仅用于支持作者继续维护。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey, height: 1.5),
            ),
            const SizedBox(height: 32),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 300),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.asset(
                  'assets/images/support_author_wechat.png',
                  fit: BoxFit.contain,
                ),
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              '推荐使用微信扫码打赏',
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
            const SizedBox(height: 32),
            const Divider(),
            const SizedBox(height: 16),
            const Text(
              '感谢每一位用户的支持与信任',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// 判断是否应展示“支持作者”入口。
/// Android 和 iOS 均展示。
bool get shouldShowSupportAuthor {
  if (Platform.isAndroid) return true;
  if (Platform.isIOS) return true;
  return false;
}
