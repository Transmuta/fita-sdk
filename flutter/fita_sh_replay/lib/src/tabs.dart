// Which of the things that can be selected are tabs: which one is in front is where the user is, and no answer. TabBar and
// NavigationBar say so in their semantics, and these do not. Their classes are known by name, because Flutter has them
// and so do the packages that replace it. In an app built with --obfuscate the names are others: they are then covered,
// as an answer is.

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

const _bars = {'BottomNavigationBar', 'NavigationRail', 'CupertinoTabBar'};
// The part of a bar that is a tab: the rest of it, as what is at the end of a rail, is of the app. The last one has only
// tabs in it.
const _parts = {'_BottomNavigationTile', '_RailDestination', 'CupertinoTabBar'};

/// The tabs that do not say that they are.
class Tabs {
  // what a widget drew stays its own for as long as it lives
  final _known = Expando<bool>();
  final _names = <Type, String>{};
  bool _looked = false;

  /// Another reading of the tree begins.
  void start() => _looked = false;

  /// Whether [it], which says whether it is selected, is a tab. The widgets are only looked at when it is a new one.
  bool has(RenderObject it) {
    final known = _known[it];
    if (known != null) return known;
    if (!_looked) {
      _looked = true;
      final root = WidgetsBinding.instance.rootElement;
      if (root != null) _look(root, isBar: false, isTab: false);
    }
    return _known[it] ??= false;
  }

  void _look(Element it, {required bool isBar, required bool isTab}) {
    var (inBar, inTab) = (isBar, isTab);
    if (it is RenderObjectElement) {
      if (inTab) {
        if (it.renderObject case final SemanticsAnnotationsMixin own when own.properties.selected != null) {
          _known[own] = true;
          return; // what is in it is not another one
        }
      }
    } else {
      final type = it.widget.runtimeType;
      final name = _names[type] ??= type.toString();
      inBar = inBar || _bars.contains(name);
      inTab = inTab || (inBar && _parts.contains(name));
    }
    it.visitChildren((child) => _look(child, isBar: inBar, isTab: inTab));
  }
}
