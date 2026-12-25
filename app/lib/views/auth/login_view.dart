import 'package:flutter/services.dart';
import 'package:fensy/providers/auth_provider.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class LoginView extends ConsumerStatefulWidget {
  const LoginView({super.key});

  @override
  ConsumerState<LoginView> createState() => _LoginViewState();
}

class _LoginViewState extends ConsumerState<LoginView> {
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _passwordFocus = FocusNode();
  bool _obscurePassword = true;

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (ref.read(authProvider).isSubmitting) return;
    TextInput.finishAutofillContext();
    await ref.read(authProvider.notifier).login(
          _usernameController.text,
          _passwordController.text,
        );
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authProvider);
    final colorScheme = Theme.of(context).colorScheme;
    final bannerText = auth.errorMessage ?? auth.noticeMessage;
    final isError = auth.errorMessage != null;

    return Scaffold(
      backgroundColor: SurfaceLevel.page.colorOf(colorScheme),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Container(
                padding: const EdgeInsets.all(28),
                decoration: ShapeDecoration(
                  color: SurfaceLevel.card.colorOf(colorScheme),
                  shape: AppShape.xl,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        ClipRSuperellipse(
                          borderRadius: AppRadius.md,
                          child: Image.asset(
                            'assets/images/app_icon.png',
                            width: 44,
                            height: 44,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Container(
                              width: 44,
                              height: 44,
                              decoration: ShapeDecoration(
                                color: colorScheme.primary.withValues(alpha: 0.16),
                                shape: AppShape.md,
                              ),
                              child: Icon(
                                Icons.play_arrow_rounded,
                                color: colorScheme.primary,
                                size: 26,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Text(
                            'Sign in to Fensy',
                            style: AppTextStyle.title3.of(
                              context,
                              emphasized: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    AutofillGroup(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            decoration: ShapeDecoration(
                              color: SurfaceLevel.inset.colorOf(colorScheme),
                              shape: AppShape.md,
                            ),
                            child: TextField(
                              key: const ValueKey('login-username-field'),
                              controller: _usernameController,
                              enabled: !auth.isSubmitting,
                              autofillHints: const [AutofillHints.username],
                              textInputAction: TextInputAction.next,
                              onSubmitted: (_) => _passwordFocus.requestFocus(),
                              style: AppTextStyle.body.of(context),
                              decoration: const InputDecoration(
                                hintText: 'Username',
                                prefixIcon:
                                    Icon(Icons.person_outline, size: 19),
                                border: InputBorder.none,
                                contentPadding: EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 14,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          Container(
                            decoration: ShapeDecoration(
                              color: SurfaceLevel.inset.colorOf(colorScheme),
                              shape: AppShape.md,
                            ),
                            child: TextField(
                              key: const ValueKey('login-password-field'),
                              controller: _passwordController,
                              focusNode: _passwordFocus,
                              enabled: !auth.isSubmitting,
                              autofillHints: const [AutofillHints.password],
                              obscureText: _obscurePassword,
                              textInputAction: TextInputAction.done,
                              onSubmitted: (_) => _submit(),
                              style: AppTextStyle.body.of(context),
                              decoration: InputDecoration(
                                hintText: 'Password',
                                prefixIcon:
                                    const Icon(Icons.lock_outline, size: 19),
                                suffixIcon: IconButton(
                                  tooltip: _obscurePassword
                                      ? 'Show password'
                                      : 'Hide password',
                                  icon: Icon(
                                    _obscurePassword
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    size: 19,
                                  ),
                                  onPressed: () {
                                    setState(() {
                                      _obscurePassword = !_obscurePassword;
                                    });
                                  },
                                ),
                                border: InputBorder.none,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 14,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    AnimatedSize(
                      duration: context.motionDuration(kMotionFast),
                      curve: kEaseOutStrong,
                      alignment: Alignment.topCenter,
                      child: bannerText != null
                          ? Padding(
                              padding: const EdgeInsets.only(top: 14),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: ShapeDecoration(
                                  color: isError
                                      ? colorScheme.errorContainer
                                      : SurfaceLevel.block.colorOf(colorScheme),
                                  shape: AppShape.md,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      isError
                                          ? Icons.error_outline
                                          : Icons.info_outline,
                                      size: 17,
                                      color: isError
                                          ? colorScheme.onErrorContainer
                                          : colorScheme.primary,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        bannerText,
                                        style: AppTextStyle.caption1
                                            .of(context)
                                            .copyWith(
                                              color: isError
                                                  ? colorScheme.onErrorContainer
                                                  : colorScheme.onSurface,
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          : const SizedBox(width: double.infinity, height: 0),
                    ),
                    const SizedBox(height: 20),
                    SizedBox(
                      height: 46,
                      child: FilledButton(
                        key: const ValueKey('login-submit-button'),
                        style: FilledButton.styleFrom(
                          shape: AppShape.md,
                        ),
                        onPressed: auth.isSubmitting ? null : _submit,
                        child: auth.isSubmitting
                            ? SizedBox.square(
                                dimension: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.2,
                                  color: colorScheme.onPrimary,
                                ),
                              )
                            : const Text('Sign In'),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        GlyphIcon(
                          AppGlyphs.lock,
                          size: 13,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'Admin-issued accounts only',
                            textAlign: TextAlign.center,
                            style: AppTextStyle.caption2.of(context).copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
