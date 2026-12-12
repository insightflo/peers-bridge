import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// Protects modal bottom sheet content against both Android 15+ edge-to-edge
/// bottom system navigation bars (`SafeArea(top: false)`) and the soft
/// keyboard (`MediaQuery.viewInsetsOf(context).bottom`) with zero
/// double-padding.
///
/// How the math works in Flutter:
/// - Keyboard closed (`viewPadding.bottom = 48`, `viewInsets.bottom = 0`):
///   the outer [Padding] adds `0`, and `SafeArea(top: false)` consumes
///   `padding.bottom = 48`, keeping bottom actions/inputs cleanly above the
///   3-button navigation bar.
/// - Keyboard open (`viewPadding.bottom = 48`, `viewInsets.bottom = 300`):
///   Flutter reduces `MediaQuery.padding.bottom` to `max(0, 48 - 300) = 0`,
///   so `SafeArea(top: false)` adds `0` and the outer [Padding] adds exact
///   `300` (zero double-padding).
///
/// Bottom `viewInsets` are consumed via
/// `MediaQuery.removeViewInsets(removeBottom: true)` before [SafeArea] runs, so
/// nested [AppSheetSafeArea] widgets (or any inner `viewInsets.bottom` reader)
/// never see the keyboard inset a second time. Nested usage is therefore
/// strictly idempotent: opening the keyboard applies exact 1× padding with zero
/// double-padding, no matter how many [AppSheetSafeArea] layers wrap the sheet.
///
/// Contract: wrapped sheets MUST NOT add their own inner
/// `MediaQuery.viewInsetsOf(context).bottom` padding.
/// For [DraggableScrollableSheet], place [AppSheetSafeArea] INSIDE the
/// draggable sheet's `builder` rather than wrapping [DraggableScrollableSheet]
/// externally so the sheet does not shrink/jump fractionally when the IME opens.
class AppSheetSafeArea extends StatelessWidget {
  const AppSheetSafeArea({
    super.key,
    required this.child,
    this.padding = EdgeInsets.zero,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final content = padding == EdgeInsets.zero
        ? child
        : Padding(padding: padding, child: child);
    return Padding(
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: MediaQuery.removeViewInsets(
        context: context,
        removeBottom: true,
        child: SafeArea(top: false, child: content),
      ),
    );
  }
}

/// Opens a modal bottom sheet with top/side safe-area protection
/// (`useSafeArea: true`) and [AppSheetSafeArea] bottom protection.
///
/// Unless the caller overrides them, the sheet keeps the soft concentric
/// [AppRadius.sheet] top corners from `bottomSheetTheme` and clips its content
/// to that silhouette, so no child surface paints a sharper corner over it.
Future<T?> showAppModalBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = true,
  bool showDragHandle = false,
  Color? backgroundColor,
  ShapeBorder? shape,
  Clip? clipBehavior,
  bool isDismissible = true,
  bool enableDrag = true,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    useSafeArea: true,
    showDragHandle: showDragHandle,
    backgroundColor: backgroundColor,
    shape:
        shape ??
        const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(AppRadius.sheet),
          ),
        ),
    clipBehavior: clipBehavior ?? Clip.antiAlias,
    isDismissible: isDismissible,
    enableDrag: enableDrag,
    builder: (ctx) => AppSheetSafeArea(child: builder(ctx)),
  );
}
