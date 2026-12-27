import 'package:app/ui/core/themes/themes.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../states/home_state.dart';
import '../viewmodels/home_viewmodel.dart';

typedef _SessionDrag = ({HomeItem item, int? groupId});

/// One recognizer owns the hold: releasing without dragging opens the menu.
/// A quick swipe is still won by the enclosing scrollable.
class DraggableSession extends StatefulWidget {
  const DraggableSession({
    super.key,
    required this.item,
    required this.groupId,
    required this.onMenu,
    required this.child,
  });

  final HomeItem item;
  final int? groupId;
  final VoidCallback onMenu;
  final Widget child;

  @override
  State<DraggableSession> createState() => _DraggableSessionState();
}

// Intercept the recognizer before Flutter hit-tests each move. onDragUpdate
// runs after that hit-test, and onDragEnd cannot distinguish cancel from up.
class _SessionDraggable extends LongPressDraggable<_SessionDrag> {
  const _SessionDraggable({
    required super.data,
    required super.feedback,
    required super.child,
    required this.start,
  }) : super(
         maxSimultaneousDrags: 1,
         dragAnchorStrategy: pointerDragAnchorStrategy,
       );

  final Drag Function(Offset, Drag) start;

  @override
  DelayedMultiDragGestureRecognizer createRecognizer(
    GestureMultiDragStartCallback onStart,
  ) => super.createRecognizer((position) {
    final avatar = onStart(position);
    return avatar == null ? null : start(position, avatar);
  });
}

class _DraggableSessionState extends State<DraggableSession>
    with AutomaticKeepAliveClientMixin
    implements Drag {
  final _moving = ValueNotifier(false);
  late Offset _origin;
  late Offset _pointer;
  Drag? _avatar;
  EdgeDraggingAutoScroller? _scroller;

  @override
  bool get wantKeepAlive => _avatar != null;

  Drag _start(Offset position, Drag avatar) {
    _avatar = avatar;
    updateKeepAlive();
    _origin = _pointer = position;
    _moving.value = false;
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable != null) {
      _scroller = EdgeDraggingAutoScroller(
        scrollable,
        velocityScalar: 16,
        onScrollViewScrolled: _refreshTarget,
      );
    }
    return this;
  }

  @override
  void update(DragUpdateDetails details) {
    if (!mounted) return;
    _pointer += details.delta;
    final delta = _moving.value ? details.delta : _pointer - _origin;
    if (!_moving.value && delta.distance <= kTouchSlop) return;
    _moving.value = true;
    _avatar?.update(DragUpdateDetails(globalPosition: _pointer, delta: delta));
    _autoScroll();
  }

  void _autoScroll() {
    _scroller?.startAutoScrollIfNecessary(
      Rect.fromCenter(center: _pointer, width: 1, height: 96),
    );
  }

  void _refreshTarget() {
    if (!mounted || !_moving.value) return;
    // Scrolling can bring a new header under a stationary pointer.
    _avatar?.update(DragUpdateDetails(globalPosition: _pointer));
    _autoScroll();
  }

  @override
  void end(DragEndDetails details) {
    if (!mounted || !_moving.value) {
      cancel();
      if (mounted) widget.onMenu();
      return;
    }
    final avatar = _stop();
    avatar?.update(DragUpdateDetails(globalPosition: _pointer));
    avatar?.end(details);
  }

  @override
  void cancel() {
    _stop()?.cancel();
  }

  Drag? _stop() {
    final avatar = _avatar;
    _avatar = null;
    final scroller = _scroller;
    _scroller = null;
    if (scroller != null && scroller.scrolling) {
      scroller.stopAutoScroll();
      // A driven scroll ignores pointer hits until its animation ends. Cancel
      // the current step before hit-testing the header under the release.
      if (mounted && scroller.scrollable.mounted) {
        final position = scroller.scrollable.position;
        position.jumpTo(position.pixels);
      }
    }
    if (mounted) updateKeepAlive();
    return avatar;
  }

  @override
  void dispose() {
    _scroller?.stopAutoScroll();
    _moving.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Semantics(
      onLongPress: widget.onMenu,
      child: _SessionDraggable(
        data: (item: widget.item, groupId: widget.groupId),
        start: _start,
        feedback: ValueListenableBuilder<bool>(
          valueListenable: _moving,
          builder: (_, moving, child) =>
              moving ? child! : const SizedBox.shrink(),
          child: FractionalTranslation(
            translation: const Offset(-0.5, -1.3),
            child: Material(
              elevation: 4,
              color: context.colors.accent,
              shape: const StadiumBorder(),
              child: Container(
                constraints: const BoxConstraints(maxWidth: 240),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Text(
                  widget.item.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.typo.sansBody.copyWith(
                    color: context.colors.onAccent,
                  ),
                ),
              ),
            ),
          ),
        ),
        child: widget.child,
      ),
    );
  }
}

/// A null destination is the ungrouped machine area.
class SessionDropTarget extends StatelessWidget {
  const SessionDropTarget({super.key, this.groupId, required this.child});

  final int? groupId;
  final Widget child;

  @override
  Widget build(BuildContext context) => DragTarget<_SessionDrag>(
    onWillAcceptWithDetails: (details) => details.data.groupId != groupId,
    onAcceptWithDetails: (details) =>
        context.read<HomeViewModel>().moveSession(details.data.item, groupId),
    builder: (context, candidates, _) => Container(
      width: double.infinity,
      foregroundDecoration: candidates.isEmpty
          ? null
          : BoxDecoration(
              color: context.colors.accent.withValues(alpha: 0.15),
              border: Border.all(color: context.colors.accent, width: 2),
              borderRadius: BorderRadius.circular(8),
            ),
      child: child,
    ),
  );
}
