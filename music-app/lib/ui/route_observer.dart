import 'package:material_ui/material_ui.dart';

/// 全局路由观察者，供首页感知其它页面（歌词、每日推荐、播放记录等）返回事件。
final RouteObserver<ModalRoute<dynamic>> appRouteObserver =
    RouteObserver<ModalRoute<dynamic>>();
