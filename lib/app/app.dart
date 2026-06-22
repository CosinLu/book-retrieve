import 'package:flutter/material.dart';
import '../core/app_maintenance_service.dart';
import '../features/import/import_task_service.dart';
import '../features/library/library_page.dart';
import '../features/search/search_page.dart';
import '../features/import/import_page.dart';

class BookRetrieveApp extends StatelessWidget {
  const BookRetrieveApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '书证寻章',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _currentIndex = 0;
  bool _maintenanceRunning = false;

  final _pages = const [
    LibraryPage(),
    SearchPage(),
    ImportPage(),
  ];

  @override
  void initState() {
    super.initState();
    _initializeTaskService();
    _runMaintenance();
  }

  void _initializeTaskService() {
    // 首帧渲染后再恢复未完成的导入任务，避免阻塞启动。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ImportTaskService().initialize();
    });
  }

  Future<void> _runMaintenance() async {
    if (AppMaintenanceService.isRunning) return;
    if (!mounted) return;
    setState(() => _maintenanceRunning = true);
    try {
      await AppMaintenanceService().run();
    } catch (e) {
      debugPrint('HomePage maintenance error: $e');
    }
    if (mounted) {
      setState(() => _maintenanceRunning = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          if (_maintenanceRunning)
            const MaterialBanner(
              content: Text('正在更新索引，请稍后…'),
              leading: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              actions: [SizedBox.shrink()],
            ),
          Expanded(child: _pages[_currentIndex]),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) => setState(() => _currentIndex = index),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.library_books), label: '书库'),
          NavigationDestination(icon: Icon(Icons.search), label: '搜索'),
          NavigationDestination(icon: Icon(Icons.add), label: '导入'),
        ],
      ),
    );
  }
}
