import 'package:bobo_learning/ui/features/comments/view_models/comments_view_model.dart';
import 'package:flutter/widgets.dart';

class CommentsScope extends InheritedWidget {
  const CommentsScope({required this.viewModel, required super.child, super.key});
  final CommentsViewModel viewModel;
  static CommentsViewModel? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CommentsScope>()?.viewModel;
  @override
  bool updateShouldNotify(CommentsScope oldWidget) => oldWidget.viewModel != viewModel;
}
