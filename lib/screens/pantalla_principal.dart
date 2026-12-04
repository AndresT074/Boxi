import 'dart:io';
import 'dart:ui' as ui;
import 'dart:convert';
import 'dart:async';
import 'dart:math';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:sqflite/sqflite.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:reorderable_grid_view/reorderable_grid_view.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import '../database/db_helper.dart';
import 'pantalla_proveedores.dart';
import 'pantalla_inventario.dart';
import 'servicio_fidelidad.dart';
import 'pantalla_registrar_pedido.dart';
import 'pantalla_gestion_pedidos.dart';
import 'pantalla_vendedores.dart';
import 'pantalla_clientes.dart';
import 'pantalla_fidelidad.dart';
import 'pantalla_presupuestos.dart';
import 'pantalla_bienvenida.dart';
import 'pantalla_premium.dart';
import 'servicio_respaldo.dart';
import 'servicio_auth.dart';
import 'servicio_nube.dart';
import 'servicio_tema.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'servicio_anuncios.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'servicio_notificaciones.dart';
import 'package:flutter/foundation.dart'; 
import 'package:app_links/app_links.dart';

String optimizarUrlCloudinary(String urlOriginal, {int width = 400}) {
  if (urlOriginal.isEmpty) return urlOriginal;
  if (!urlOriginal.contains('cloudinary.com') || urlOriginal.contains('q_auto')) {
    return urlOriginal;
  }
  return urlOriginal.replaceFirst(
    '/upload/', 
    '/upload/c_limit,w_$width,q_auto,f_auto/'
  );
}

Uint8List? decodificarBase64Aislado(String b64) {
  try { 
    // Limpiamos espacios o saltos de línea basura que corrompen el Base64
    String clean = b64.replaceAll(RegExp(r'\s+'), '');
    return base64Decode(clean); 
  } catch(e) { 
    return null; // Si está corrupto, devuelve null pacíficamente
  }
}
class PantallaPrincipal extends StatefulWidget {
  final bool esAdmin;
  const PantallaPrincipal({super.key, this.esAdmin = true});
  @override
  State<PantallaPrincipal> createState() => _PantallaPrincipalState();
}

class _PantallaPrincipalState extends State<PantallaPrincipal>
    with WidgetsBindingObserver {
  List<Map<String, dynamic>> productos = [];
  List<Map<String, dynamic>> filtrados = [];
  List<Map<String, dynamic>> carrito = [];
  final Map<int, TextEditingController> _cantControllers = {};
  int _cantidadSolicitudes = 0;
  bool _primeraCargaSolicitudes = true;
  bool _cargandoInicial = true;
  bool _reordenandoLocalmente =
      false; // 👈 Bloquea el rebote de Firebase mientras arrastras
  StreamSubscription? _subSolicitudes;
  StreamSubscription? _subSyncTriggers; 
  String _logoPath = "";
  ImageProvider? _logoImageCached; 
  String _nombreNegocio = "MI NEGOCIO";
  bool _esPremium = false;
  bool _estaBuscando = false;
  bool _procesandoImagen = false;
  bool _mostrarAvisoReorganizar = true;
  Timer? _timerReorden;
  Map<String, bool> _categoriasExpandidasBackup = {}; 
  double _alturaCarrito = 150.0;
  bool _isDraggingCarrito = false;
  final double _minAltura = 0;
  bool _aplicarDescuentoGlobal = false;
  double _descuentoGlobalPct = 0.0;
  int _badgeInventario = 0;
  int _badgePedidos = 0;
  int _badgeFidelidad = 0; 
  int _columnasIndex = 2;
  final List<int> _colsVertical = [4, 3, 2, 1];
  final List<int> _colsHorizontal = [8, 5, 3, 1];
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _nombreController = TextEditingController();
  bool _mostrarModalNombre = false;
  final Map<int, Uint8List> _fotoCache = {};
  List<Map<String, dynamic>> categorias = [];
  Map<String, bool> categoriasExpandidas = {};
  final ScrollController _mainScroll = ScrollController();
  Timer? _autoScrollTimer;
  final Set<String> _categoriasEnModoEliminacion = {};
  String _localBoxiPath = ""; 
  static bool _initialLinkProcesado = false;
  late final AppLinks _appLinks;
  StreamSubscription<Uri>? _linkSubscription;

  @override
  void initState() {
    super.initState();
    _inicializarTodo(); // 🔥 INICIALIZACIÓN SECUENCIAL SIN CONCURRENCIA
    _initDeepLinks();
    WidgetsBinding.instance.addObserver(this);
  }

  Future<void> _inicializarTodo() async {
    try {
      await _cargarConfig();
      await _cargar(); // 👈 1. Carga SQLite al instante (0 ms). Si hay productos, se ven ya.

      if (productos.isNotEmpty && mounted) {
        setState(() => _cargandoInicial = false);
      }

      await _intentarSincronizacionNube(); // 2. Comprueba la nube en segundo plano
      await _cargar(); // 3. Refresca si la nube trajo algo nuevo
    } catch (e) {
      debugPrint("Error en inicialización secuencial: $e");
    } finally {
      if (mounted) {
        setState(() => _cargandoInicial = false);
      }
      ServicioNotificaciones.inicializar();
      _escucharSolicitudes();
    }
  }

  Future<void> _intentarSincronizacionNube() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    
    final prefs = await SharedPreferences.getInstance();

    // Validar perfil solo una vez al día para ahorrar lecturas
    String hoy = DateTime.now().toIso8601String().substring(0, 10);
    if (prefs.getString('perfil_descargado_fecha') != hoy) {
      await ServicioNube.descargarPerfilNube(user.uid);
      await prefs.setString('perfil_descargado_fecha', hoy);
      await _cargarConfig();
    }

    await ServicioNube.procesarColaOffline();

    // 🚀 AUTO-OPTIMIZACIÓN INMEDIATA AL ABRIR LA APP (Solo para usuarios Pro)
    if (_esPremium && await ServicioNube.tieneInternet()) {
      bool yaPasaALiviano =
          prefs.getBool('catalogo_optimizado_v1_${user.uid}') ?? false;
      if (!yaPasaALiviano) {
        debugPrint(
          "⚡ Auto-optimizando catálogo web a versión ultra liviana...",
        );
        await ServicioNube.compilarYSubirCatalogoRTDB();
        await prefs.setBool('catalogo_optimizado_v1_${user.uid}', true);
      }
    }

    // Actualizar Token FCM únicamente si cambió el token
    try {
      String? fcmToken = await FirebaseMessaging.instance.getToken();
      String? tokenGuardado = prefs.getString('fcm_token_guardado');
      if (fcmToken != null && fcmToken != tokenGuardado) {
        await FirebaseFirestore.instance
            .collection('usuarios').doc(user.uid)
            .set({'fcm_token': fcmToken}, SetOptions(merge: true));
        await prefs.setString('fcm_token_guardado', fcmToken);
      }
    } catch (e) { debugPrint("Error FCM: $e"); }

    // 3. Verificación de cambios ligeros en Realtime DB
    await _sincronizarSoloSiHayCambios();

    // Refrescar productos en pantalla por si la descarga de inicio trajo datos nuevos
    await _cargar();
  }
  
  @override
  void dispose() {
    _linkSubscription?.cancel();
    _subSolicitudes?.cancel();
    _subSyncTriggers?.cancel();
    _timerReorden?.cancel();
    _autoScrollTimer?.cancel();
    // 🔥 Limpiar variables
    _nombreController.dispose();
    _searchCtrl.dispose();
    
    // 🔥 Desechar los controladores de scroll de forma segura
    if (_mainScroll.hasClients) _mainScroll.jumpTo(0);
    _mainScroll.dispose();

    for (var ctrl in _cantControllers.values) {
      ctrl.dispose();
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PantallaPremium.verificarExpiracionSuscripcion().then((
        sigueVigente,
      ) async {
        if (!sigueVigente && mounted) {
          await _cargarConfig();
        }
      });
      ServicioNube.procesarColaOffline().then((_) async {
        await _sincronizarSoloSiHayCambios();
        if (mounted) {
          await _cargar();
        }
      });
      debugPrint(
        "▶️ App en primer plano: Cola offline procesada e inventario recargado.",
      );
    }
  }
  
  Future<void> _cargarConfig() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    final user = FirebaseAuth.instance.currentUser;
    if (user != null) {
      await prefs.setString('user_uid', user.uid);
    }
    FirebaseAnalytics.instance.logAppOpen();
    
    Directory? extDir;
    if (Platform.isAndroid) {
      try { extDir = await getExternalStorageDirectory(); } catch (_) {}
    }
    extDir ??= await getApplicationDocumentsDirectory();
    _localBoxiPath = prefs.getString('local_boxi_path') ?? "${extDir.path}/Boxi";
    
    await PantallaPremium.verificarExpiracionSuscripcion();
    String nombre = prefs.getString('nombre_negocio') ?? "MI NEGOCIO";
    String nuevaPath = prefs.getString('logo_path') ?? "";
    bool nuevoPremium = prefs.getBool('es_premium') ?? false;

    if (nuevaPath != _logoPath || _logoImageCached == null) {
      if (nuevaPath.isNotEmpty) {
        // 🔥 Comprobamos asincrónicamente sin congelar el hilo principal
        String? rutaSegura = await ServicioNube.obtenerRutaLegibleSegura(nuevaPath);

        if (rutaSegura != null) {
          _logoImageCached = FileImage(File(rutaSegura));
        } else {
          if (nuevaPath.startsWith('http')) {
            _logoImageCached = NetworkImage(nuevaPath);
            final appDir = await getApplicationDocumentsDirectory();
            ServicioNube.descargarFotoIndividualEnSegundoPlano(nuevaPath, '${appDir.path}/Boxi');
          } else if (nuevaPath.length > 500) {
            try { _logoImageCached = MemoryImage(base64Decode(nuevaPath)); } catch (_) { _logoImageCached = null; }
          } else {
            _logoImageCached = null;
          }
        }
      } else {
        _logoImageCached = null;
      }
    }

    setState(() {
      _nombreNegocio = (nombre == "nombredenegocioaqui") ? "MI NEGOCIO" : nombre;
      _logoPath = nuevaPath;
      _esPremium = nuevoPremium;
    });
    FirebaseAnalytics.instance.setUserProperty(name: 'nombre_negocio', value: _nombreNegocio);
  }

  Future<void> _cargar() async {
    final db = await DBHelper.instance.database;
    
    final data = await db.query(
      'productos',
      columns: [
        'id',
        'nombre',
        'precio_compra',
        'precio_venta',
        'descuento',
        'fecha_fin_descuento',
        'stock',
        'descripcion',
        'variantes',
        'orden',
        'activo',
        'ultima_modificacion',
        'categoria',
        'foto_path',
      ],
      where: 'activo = 1',
      orderBy: 'orden ASC, id DESC',
    );
    final catData = await db.query('categorias', orderBy: 'orden ASC, id DESC');
    
    List<Map<String, dynamic>> datosEditables = data.map((e) {
      var item = Map<String, dynamic>.from(e);
      item['descuento'] = obtenerDescuentoVigente(
        item['descuento'],
        item['fecha_fin_descuento'],
      );
      return item;
    }).toList();
    bool necesitaForzarNube = false;
    for (int i = 0; i < datosEditables.length; i++) {
      if (datosEditables[i]['orden'] == null) {
        datosEditables[i]['orden'] = i;
        await db.update('productos', {'orden': i},
            where: 'id = ?', whereArgs: [datosEditables[i]['id']]);
        necesitaForzarNube = true;
      }
    }
    if (necesitaForzarNube && _esPremium) {
      await ServicioNube.compilarYSubirCatalogoRTDB();
    }
    int productosAgotados = 0;
    for (var p in datosEditables) {
      String varStr = p['variantes']?.toString() ?? "";
      if (varStr.length > 5) {
        try {
          var dec = jsonDecode(varStr);
          if (dec.isNotEmpty && !dec[0].containsKey('grupo')) {
            for (var o in dec) {
              if ((o['stock'] as int) <= 0) productosAgotados++;
            }
          } else {
            for (var g in dec) {
              if (!g.containsKey('grupo')) continue;
              for (var o in g['opciones']) {
                if ((o['stock'] as int) <= 0) productosAgotados++;
              }
            }
          }
        } catch (e) {}
      } else {
        if ((p['stock'] as int? ?? 0) <= 0) productosAgotados++;
      }
    }
    var pedData = await db.rawQuery(
      "SELECT COUNT(*) as c FROM pedidos WHERE estado IN ('Pendiente', 'Entregado sin Pago')",
    );
    int pedidosAtascados = Sqflite.firstIntValue(pedData) ?? 0;

    int pendientesFidelidad = 0;
    final user = FirebaseAuth.instance.currentUser;
    if (user != null) {
      try {
        final invs = await ServicioFidelidad.obtenerInvitacionesPendientes(
          user.uid,
        );
        pendientesFidelidad = invs.length;
      } catch (_) {}
    }

    if (!mounted) return;
    setState(() {
      categorias = catData.map((e) => Map<String, dynamic>.from(e)).toList();
      productos = datosEditables;
      filtrados = List.from(datosEditables);
      _badgeInventario = productosAgotados;
      _badgePedidos = pedidosAtascados;
      _badgeFidelidad = pendientesFidelidad; // 👈 Asigna el conteo
      _aplicarFiltro();
    });
  }

  // 🔥 NUEVO: Buscador ultra rápido O(1) de archivos locales fijos para la cuadrícula
  String? _obtenerRutaFisicaLegibleSync(String urlOPath) {
    if (urlOPath.isEmpty) return null;
    if (!urlOPath.startsWith('http')) {
      try {
        final f = File(urlOPath);
        if (f.existsSync() && f.lengthSync() > 0) return urlOPath;
      } catch (_) {}
      return null;
    }

    String rawName = urlOPath.split('/').last.split('?').first;
    String nameWithExt = rawName.contains('.') ? rawName : '$rawName.jpg';
    String id = rawName.split('.').first;

    final candidatos = [
      File('$_localBoxiPath/$nameWithExt'),
      File('$_localBoxiPath/$id.png'),
      File('$_localBoxiPath/$id.jpg'),
      File('$_localBoxiPath/Variantes/$nameWithExt'),
      File('$_localBoxiPath/Variantes/$id.png'),
      File('$_localBoxiPath/Variantes/$id.jpg'),
    ];

    for (var f in candidatos) {
      try {
        if (f.existsSync() && f.lengthSync() > 0) {
          return f.path;
        }
      } catch (_) {}
    }
    return null;
  }

  void _escucharSolicitudes() {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    
    // 1. Escuchador de Pedidos Web desde Firestore
    if (_subSolicitudes == null) {
      _subSolicitudes = FirebaseFirestore.instance
          .collection('solicitudes')
          .where('adminId', isEqualTo: user.uid)
          .where('estado', isEqualTo: 'pendiente')
          .snapshots()
          .listen(
            (snap) {
              final ahora = DateTime.now();
              WriteBatch batch = FirebaseFirestore.instance.batch();
              bool hayExpirados = false;
              
              if (!_primeraCargaSolicitudes) {
                for (var change in snap.docChanges) {
                  if (change.type == DocumentChangeType.added) {
                    SharedPreferences.getInstance().then((prefs) {
                      prefs.setString('ultima_revision_pedidos',
                          DateTime.now().toIso8601String());
                    });
                  }
                }
              }
              _primeraCargaSolicitudes = false;
              
              for (var doc in snap.docs) {
                final data = doc.data();
                if (data.containsKey('expireAt')) {
                  Timestamp expireAt = data['expireAt'];
                  if (expireAt.toDate().isBefore(ahora)) {
                    batch.delete(doc.reference);
                    hayExpirados = true;
                  }
                }
              }
              if (hayExpirados) batch.commit();
              if (mounted) {
                setState(() => _cantidadSolicitudes = snap.docs.length);
              }
            },
            onError: (e) =>
                debugPrint("Error suscripción solicitudes web: $e"),
          );
    }

    // 2. 🔥 Escuchador en tiempo real directamente sobre el Catálogo Web
    if (_subSyncTriggers == null) {
      bool esPrimerEvento = true;
      _subSyncTriggers = ServicioNube.escucharCambiosNubeRTDB(() async {
        if (esPrimerEvento) {
          esPrimerEvento = false;
          return;
        }
        // 🛑 Si estás moviendo productos con el dedo, ignora el eco de la nube
        if (_reordenandoLocalmente) {
          return;
        }
        final uid = FirebaseAuth.instance.currentUser?.uid;
        if (uid != null) {
          debugPrint(
            "🔔 Cambio en catalogos_web detectado. Sincronizando borrados y recargando pantalla...",
          );
          await ServicioNube.sincronizarBorradosFisicos(uid, 'productos');
          if (mounted) {
            await _cargar();
          }
        }
      });
    }
  }

  Future<void> _initDeepLinks() async {
    try {
      _appLinks = AppLinks();

      // 🔥 SOLO lee el enlace inicial la primera vez que se abre la app
      if (!_initialLinkProcesado) {
        _initialLinkProcesado = true;
        final Uri? initialUri = await _appLinks.getInitialLink();
        if (initialUri != null) _procesarUriFidelidad(initialUri);
      }

      // Escuchar nuevos enlaces si la app ya está abierta
      _linkSubscription = _appLinks.uriLinkStream.listen((Uri uri) {
        _procesarUriFidelidad(uri);
      }, onError: (err) {
        debugPrint("Error escuchando deep link: $err");
      });
    } catch (e) {
      debugPrint("Error inicializando app_links: $e");
    }
  }

  void _procesarUriFidelidad(Uri uri) async {
    String? token = uri.queryParameters['token'];
    
    if (token == null || token.isEmpty) {
      String uriStr = uri.toString();
      if (uriStr.contains("token=")) {
        token = uriStr.split("token=").last.split("&").first;
      }
    }

    if (token != null && token.isNotEmpty) {
      token = token.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_]'), '');

      final prefs = await SharedPreferences.getInstance();

      // 🔥 PERMITIR QUE EL VENDEDOR TAMBIÉN PUEDA RECLAMAR (Para clientes de iPhone)
      await prefs.setString('pending_fidelidad_token', token);
      debugPrint("🎁 Token guardado limpio: $token");
      if (mounted) {
        setState(() {}); // Muestra el banner morado
      }
    }
  }

  Widget _buildBannerFidelidadPendiente() {
    return FutureBuilder<String?>(
      key: const ValueKey('future_fidelidad_banner'),
      future: SharedPreferences.getInstance().then((p) => p.getString('pending_fidelidad_token')),
      builder: (context, snapshot) {
        if (!snapshot.hasData || snapshot.data == null || snapshot.data!.isEmpty) {
          return const SizedBox.shrink(); 
        }

        String token = snapshot.data!;

        return Container(
          key: const ValueKey('banner_fidelidad'),
          margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            gradient: const LinearGradient(colors: [Colors.purpleAccent, Color(0xFF0D47A1)]),
            borderRadius: BorderRadius.circular(20),
            boxShadow: [BoxShadow(color: Colors.purple.withOpacity(0.3), blurRadius: 10, offset: const Offset(0, 4))],
          ),
          child: Row(
            children: [
              const Icon(Icons.card_giftcard_rounded, color: Colors.white, size: 28),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text("¡Tienes un punto de fidelidad!", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
                    Text("Toca para reclamarlo en tu tarjeta.", style: TextStyle(color: Colors.white70, fontSize: 11)),
                  ],
                ),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: Colors.cyanAccent, foregroundColor: Colors.black),
                onPressed: () async {
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.remove('pending_fidelidad_token'); // 🔥 BORRADO INMEDIATO
                  if (mounted) setState(() {}); // Oculta el banner de inmediato

                  if (context.mounted) {
                    await Navigator.push(
                      context, 
                      MaterialPageRoute(builder: (_) => PantallaFidelidad(tokenParaReclamarDirecto: token))
                    );
                  }
                },
                child: const Text("RECLAMAR", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11)),
              )
            ],
          ),
        );
      },
    );
  }

  Future<void> _sincronizarSoloSiHayCambios() async {
    if (!_esPremium) return;
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || !await ServicioNube.tieneInternet()) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      bool hayCambios = false;

      final dbLocal = await DBHelper.instance.database;
      final prodsCount =
          Sqflite.firstIntValue(
            await dbLocal.rawQuery('SELECT COUNT(*) FROM productos'),
          ) ??
          0;
      final pedidosCount =
          Sqflite.firstIntValue(
            await dbLocal.rawQuery('SELECT COUNT(*) FROM pedidos'),
          ) ??
          0;
      final bool bdVacia = prodsCount == 0 && pedidosCount == 0;

      // 1. VERIFICAR DATOS PRIVADOS (Ventas, Clientes, Finanzas)
      final refPrivado = FirebaseDatabase.instance.ref(
        "datos_privados/${user.uid}/timestamp_privado",
      );
      final snapPrivado = await refPrivado.get();
      if (snapPrivado.exists) {
        int nubeTsPrivado = (snapPrivado.value as num?)?.toInt() ?? 0;
        int localTsPrivado =
            prefs.getInt('rt_timestamp_privado_${user.uid}') ?? 0;
        if (bdVacia || nubeTsPrivado > localTsPrivado) {
          await ServicioNube.descargarDatosPrivadosRTDB();
          await prefs.setInt('rt_timestamp_privado_${user.uid}', nubeTsPrivado);
          hayCambios = true;
        }
      }

      // 2. VERIFICAR INVENTARIO (Catálogo Web)
      final refCatalogo = FirebaseDatabase.instance.ref(
        "catalogos_web/${user.uid}/ultima_actualizacion",
      );
      final snapCatalogo = await refCatalogo.get();
      if (snapCatalogo.exists) {
        String nubeTsCatalogo = snapCatalogo.value?.toString() ?? "";
        String localTsCatalogo =
            prefs.getString('rt_timestamp_catalogo_${user.uid}') ?? "";
        if (bdVacia || nubeTsCatalogo != localTsCatalogo) {
          await ServicioNube.importarCatalogoDesdeRTDB(user.uid);
          await prefs.setString(
            'rt_timestamp_catalogo_${user.uid}',
            nubeTsCatalogo,
          );
          hayCambios = true;
        }
      }

      if (hayCambios) {
        await _cargar();
        debugPrint("📦 Datos actualizados desde RTDB.");
      } else {
        debugPrint("☁️ Nube al día. 0 lecturas consumidas.");
      }
    } catch (e) {
      debugPrint("Error de sincronización RTDB: $e");
    }
  }

  Future<void> _guardarOrden() async {
    if (!mounted) return;

    try {
      final db = await DBHelper.instance.database;
      final List<Map<String, dynamic>> productosBD = await db.query(
        'productos',
        columns: ['id', 'orden'],
      );

      Map<int, int> ordenesMap = {
        for (var p in productosBD)
          (p['id'] as int): (p['orden'] as num?)?.toInt() ?? -1,
      };

      Batch batchLocal = db.batch();
      bool huboCambios = false;

      for (int i = 0; i < filtrados.length; i++) {
        int idActual = filtrados[i]['id'] as int;
        int ordenActual = ordenesMap[idActual] ?? -1;

        if (ordenActual != i) {
          filtrados[i]['orden'] = i;
          batchLocal.update(
            'productos',
            {'orden': i},
            where: 'id = ?',
            whereArgs: [idActual],
          );
          huboCambios = true;
        }
      }

      if (huboCambios) {
        await batchLocal.commit(noResult: true);
        if (_esPremium) {
          // Subida en segundo plano sin congelar la pantalla
          ServicioNube.compilarYSubirCatalogoRTDB();
        }
      }
    } catch (e) {
      debugPrint("Error guardando orden de productos: $e");
    }
  }

  void _onReorderCategoria(
    List<Map<String, dynamic>> sublista,
    int oldIndex,
    int newIndex,
  ) {
    if (sublista.isEmpty ||
        oldIndex < 0 ||
        oldIndex >= sublista.length ||
        newIndex < 0 ||
        newIndex >= sublista.length)
      return;

    _reordenandoLocalmente = true; // 🛡️ Bloquea recargas externas de Firebase

    setState(() {
      final item = sublista.removeAt(oldIndex);
      sublista.insert(newIndex, item);

      String? catNombre = item['categoria'];

      int primerIndice = filtrados.indexWhere(
        (p) => p['categoria'] == catNombre,
      );
      if (primerIndice != -1) {
        filtrados.removeWhere((p) => p['categoria'] == catNombre);
        filtrados.insertAll(primerIndice, sublista);
      } else {
        // Para productos de OTROS PRODUCTOS
        int pInd = filtrados.indexWhere(
          (p) =>
              p['categoria'] == null ||
              p['categoria'].toString().trim().isEmpty,
        );
        if (pInd != -1) {
          filtrados.removeWhere(
            (p) =>
                p['categoria'] == null ||
                p['categoria'].toString().trim().isEmpty,
          );
          filtrados.insertAll(pInd, sublista);
        }
      }

      // Sincroniza la lista en memoria inmediatamente
      productos = List.from(filtrados);
    });

    _timerReorden?.cancel();
    _timerReorden = Timer(const Duration(milliseconds: 500), () async {
      await _guardarOrden();
      Future.delayed(const Duration(milliseconds: 1500), () {
        _reordenandoLocalmente = false;
      });
    });
  }

  Future<void> _validarYProcesarVenta(double total) async {
    List<String> advertencias = [];
    for (var item in carrito) {
      if (item['es_domicilio'] == true) continue;
      int cantidadPedida = item['cantidad'] ?? 0;
      int stockDisponible = 0;
      var prodEnBD = productos.firstWhere(
          (p) => p['id'] == item['id'],
          orElse: () => {});
      if (prodEnBD.isNotEmpty) {
        if (item['es_variante'] == true &&
            item['g_index'] != null &&
            item['o_index'] != null) {
          try {
            List<dynamic> grps = jsonDecode(prodEnBD['variantes']);
            stockDisponible =
                grps[item['g_index']]['opciones'][item['o_index']]['stock'];
          } catch (e) {
            stockDisponible = item['stock_real'] ?? 0;
          }
        } else {
          stockDisponible = prodEnBD['stock'] ?? 0;
        }
      } else {
        stockDisponible = item['stock_real'] ?? item['stock'] ?? 0;
      }
      if (cantidadPedida > stockDisponible) {
        advertencias.add(
            "• ${item['nombre']}\n   (Pides: $cantidadPedida | Tienes: $stockDisponible)");
      }
    }
    if (advertencias.isNotEmpty) {
      bool continuar = await showDialog(
            context: context,
            builder: (ctx) => AlertDialog(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20)),
              title: const Row(
                children: [
                  Icon(Icons.warning_amber_rounded,
                      color: Colors.orange, size: 28),
                  SizedBox(width: 10),
                  Expanded(
                      child: Text("Stock Insuficiente",
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 18))),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                        "Estás intentando vender más de lo que tienes en inventario para:",
                        style: TextStyle(fontSize: 13)),
                    const SizedBox(height: 15),
                    Text(advertencias.join("\n\n"),
                        style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            color: Colors.red)),
                    const SizedBox(height: 20),
                    const Text(
                        "¿Deseas continuar y registrar la venta de todas formas?",
                        style: TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                  ],
                ),
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text("NO, REVISAR",
                        style: TextStyle(
                            color: Colors.grey,
                            fontWeight: FontWeight.bold))),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.orange,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10))),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text("SÍ, CONTINUAR",
                      style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ) ??
          false;
      if (!continuar) return;
    }
    if (!mounted) return;
    Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => PantallaRegistrarPedido(
                carrito: carrito, totalPedido: total))).then((c) {
      if (c == true) {
        setState(() => carrito.clear());
        _cargar();
      }
    });
  }

  void _compartirCatalogo() async {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    final prefs = await SharedPreferences.getInstance();
    
    String savedFull = prefs.getString('whatsapp_admin') ?? "";
    String indicativo = prefs.getString('whatsapp_admin_indicativo') ?? "";
    String numero = prefs.getString('whatsapp_admin_numero') ?? "";

    // 🔥 REEMPLAZA ESTE BLOQUE:
    if (indicativo.isEmpty && numero.isEmpty && savedFull.isNotEmpty) {
      if (savedFull.startsWith('1') && savedFull.length == 11) {
        // 🇺🇸/🇨🇦 USA y Canadá (Indicativo de 1 dígito + 10 de celular)
        indicativo = '1';
        numero = savedFull.substring(1);
      } else if (savedFull.length >= 12) {
        // 🇲🇽/🇨🇴 Mayoría de Latam (Indicativo de 2 o 3 dígitos + 10 de celular)
        indicativo = savedFull.substring(0, savedFull.length - 10);
        numero = savedFull.substring(savedFull.length - 10);
      } else if (savedFull.length == 11) {
        // 🇪🇸/🇵🇪/🇨🇱 España, Perú, Chile, etc. (Indicativo de 2 dígitos + 9 de celular)
        indicativo = savedFull.substring(0, 2);
        numero = savedFull.substring(2);
      } else {
        // Fallback para números que no cumplan las longitudes estándar
        numero = savedFull;
      }
    }

    final TextEditingController indicativoCtrl = TextEditingController(text: indicativo);
    final TextEditingController numeroCtrl = TextEditingController(text: numero);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(context).cardColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(children: [
          Icon(Icons.screen_share, color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1), size: 28),
          const SizedBox(width: 10),
          Expanded(child: Text("Compartir Catálogo", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: isOscuro ? Colors.white : Colors.black))),
        ]),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_esPremium) ...[
                const Text("Configura tu número para recibir pedidos online y comparte tu catálogo web, o descarga la versión en PDF."),
                const SizedBox(height: 15),
                const Text("Número de WhatsApp para pedidos:", style: TextStyle(fontSize: 12)),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: indicativoCtrl,
                        keyboardType: TextInputType.number,
                        style: TextStyle(color: isOscuro ? Colors.white : Colors.black),
                        decoration: InputDecoration(
                          prefixText: "+ ",
                          prefixStyle: TextStyle(color: isOscuro ? Colors.white : Colors.black, fontWeight: FontWeight.bold),
                          border: const OutlineInputBorder(),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 5,
                      child: TextField(
                        controller: numeroCtrl,
                        keyboardType: TextInputType.phone,
                        style: TextStyle(color: isOscuro ? Colors.white : Colors.black),
                        decoration: const InputDecoration(
                          hintText: "ej: 3123456789",
                          border: OutlineInputBorder(),
                          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        ),
                      ),
                    ),
                  ],
                ),
              ] else ...[
                const Text("Genera un PDF con todos tus productos y compártelo con tus clientes."),
                const SizedBox(height: 15),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.withOpacity(0.5))
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.star, color: Colors.orange),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          "Sube a Premium para activar tu Catálogo Web interactivo y recibir pedidos directamente en tu WhatsApp.",
                          style: TextStyle(fontSize: 12, color: isOscuro ? Colors.white70 : Colors.black87),
                        ),
                      ),
                    ],
                  ),
                )
              ]
            ],
          ),
        ),
        actionsAlignment: MainAxisAlignment.center,
        actionsPadding: const EdgeInsets.only(bottom: 15, left: 15, right: 15),
        actions: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.redAccent,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () {
                        Navigator.pop(ctx);
                        _generarYCompartirPdfCatalogo();
                      },
                      icon: const Icon(Icons.picture_as_pdf, size: 18),
                      label: const Text("CATÁLOGO PDF", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 10)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _esPremium ? Colors.green : Colors.orange,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        if (!_esPremium) {
                          Navigator.push(context, MaterialPageRoute(builder: (_) => const PantallaPremium()));
                          return;
                        }
                        
                        String indClean = indicativoCtrl.text.trim().replaceAll(RegExp(r'\D'), '');
                        String numClean = numeroCtrl.text.trim().replaceAll(RegExp(r'\D'), '');
                        String numeroCompleto = "$indClean$numClean";

                        if (indClean.isEmpty || numClean.isEmpty) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("⚠️ Ingresa un número válido para tu catálogo web.")));
                          return;
                        }

                        await prefs.setString('whatsapp_admin_indicativo', indClean);
                        await prefs.setString('whatsapp_admin_numero', numClean);
                        await prefs.setString('whatsapp_admin', numeroCompleto);

                        final user = FirebaseAuth.instance.currentUser;
                        if (user != null) {
                          await FirebaseFirestore.instance.collection('usuarios').doc(user.uid).set(
                            {'whatsapp_admin': numeroCompleto}, SetOptions(merge: true)
                          );
                          
                          // 🔥 MODAL DE SELECCIÓN: ENLACE O TARJETA QR ESTILO INSTAGRAM
                          _mostrarModalOpcionesCompartirCatalogo(user.uid);
                        }
                      },
                      icon: Icon(_esPremium ? Icons.public : Icons.stars, size: 18),
                      label: Text(_esPremium ? "CATÁLOGO WEB" : "VER PREMIUM", style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 10)),
                    ),
                  ),
                ],
              ),
              // 🔥 NUEVO: Botón Guardar independiente (Solo visible si es Premium)
              if (_esPremium) ...[
                const SizedBox(height: 10),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.blueGrey,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () async {
                    String indClean = indicativoCtrl.text.trim().replaceAll(RegExp(r'\D'), '');
                    String numClean = numeroCtrl.text.trim().replaceAll(RegExp(r'\D'), '');
                    String numeroCompleto = "$indClean$numClean";

                    if (indClean.isEmpty || numClean.isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("⚠️ Completa el indicativo y el número.")));
                      return;
                    }

                    await prefs.setString('whatsapp_admin_indicativo', indClean);
                    await prefs.setString('whatsapp_admin_numero', numClean);
                    await prefs.setString('whatsapp_admin', numeroCompleto);

                    final user = FirebaseAuth.instance.currentUser;
                    if (user != null) {
                      await FirebaseFirestore.instance.collection('usuarios').doc(user.uid).set(
                        {'whatsapp_admin': numeroCompleto}, SetOptions(merge: true)
                      );
                    }
                    
                    Navigator.pop(ctx);
                    
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text("✅ Configuración guardada correctamente"), backgroundColor: Colors.green)
                      );
                    }
                  },
                  icon: const Icon(Icons.save, size: 16),
                  label: const Text("GUARDAR CONFIGURACIÓN", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11)),
                ),
              ],
              const SizedBox(height: 5),
              TextButton(
                onPressed: () => Navigator.pop(ctx), 
                child: const Text("CANCELAR", style: TextStyle(color: Colors.grey))
              )
            ],
          )
        ],
      ),
    );
  }

  // 📸 MODAL PARA ELEGIR COMPARTIR LINK O TARJETA QR INSTAGRAM
  void _mostrarModalOpcionesCompartirCatalogo(String uid) {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    String link = "https://boxi-catalogo.web.app/catalogo/?id=$uid";

    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(25)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 25),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.shade400,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 18),
              const Text(
                "Compartir Catálogo Web",
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 6),
              const Text(
                "Elige el formato en el que deseas compartir:",
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 22),

              // Opción 1: Enlace Tradicional
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(15),
                ),
                tileColor: isOscuro
                    ? Colors.white.withOpacity(0.05)
                    : Colors.grey.shade100,
                leading: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.blue.withOpacity(0.15),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.link_rounded,
                    color: Colors.blue,
                    size: 24,
                  ),
                ),
                title: const Text(
                  "Solo Enlace (Texto)",
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                ),
                subtitle: const Text(
                  "Ideal para chats de WhatsApp o mensajes directos",
                  style: TextStyle(fontSize: 11, color: Colors.grey),
                ),
                trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                onTap: () {
                  Navigator.pop(ctx);
                  Share.share(
                    "📦 ¡Hola! Te comparto mi catálogo oficial. Haz tus pedidos aquí:\n\n$link",
                  );
                },
              ),
              const SizedBox(height: 12),

              // Opción 2: Tarjeta QR estilo Instagram
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(15),
                ),
                tileColor: isOscuro
                    ? Colors.white.withOpacity(0.05)
                    : Colors.grey.shade100,
                leading: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const ui.Color.fromARGB(255, 206, 209, 217).withOpacity(0.15),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.qr_code_2_rounded,
                    color: ui.Color.fromARGB(255, 31, 177, 226),
                    size: 24,
                  ),
                ),
                title: const Text(
                  "Tarjeta QR",
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                ),
                subtitle: const Text(
                  "Imagen profesional para estados de WhatsApp e Instagram",
                  style: TextStyle(fontSize: 11, color: Colors.grey),
                ),
                trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                onTap: () {
                  Navigator.pop(ctx);
                  _generarYCompartirQr(link);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 🎨 TARJETA QR DEFINITIVA: QR GIGANTE, TEXTO GRANDE, CERO ESPACIO MUERTO Y DEGRADADO BRILLANTE
  Future<void> _generarYCompartirQr(String linkCatalogo) async {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(color: Color(0xFF0052D4)),
            SizedBox(width: 20),
            Expanded(child: Text("Diseñando tarjeta QR prémium...")),
          ],
        ),
      ),
    );

    try {
      const double width = 860;
      const double height = 1200;

      // 1. CARGAR LOGO DE BOXI
      ui.Image? imgBoxi;
      try {
        final ByteData data = await rootBundle.load('assets/icon.png');
        final codec = await ui.instantiateImageCodec(
          data.buffer.asUint8List(),
          targetWidth: 120,
        );
        final frame = await codec.getNextFrame();
        imgBoxi = frame.image;
      } catch (e) {
        debugPrint("No se pudo cargar assets/icon.png: $e");
      }

      // 2. CARGAR LOGO DEL NEGOCIO
      ui.Image? imgLogoNegocio;
      if (_logoPath.isNotEmpty) {
        try {
          Uint8List? bytes;
          if (_logoPath.startsWith('http')) {
            final res = await http
                .get(Uri.parse(_logoPath))
                .timeout(const Duration(seconds: 4));
            if (res.statusCode == 200) bytes = res.bodyBytes;
          } else if (_logoPath.length > 500) {
            bytes = base64Decode(_logoPath.replaceAll(RegExp(r'\s+'), ''));
          } else {
            File f = File(_logoPath);
            if (f.existsSync()) bytes = await f.readAsBytes();
          }
          if (bytes != null) {
            final codec = await ui.instantiateImageCodec(
              bytes,
              targetWidth: 220,
            );
            final frame = await codec.getNextFrame();
            imgLogoNegocio = frame.image;
          }
        } catch (_) {}
      }

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder, const Rect.fromLTWH(0, 0, width, height));

      // 3. FONDO BRILLANTE, LLAMATIVO Y LUMINOSO (AZUL ELÉCTRICO ➔ PÚRPURA NEÓN ➔ VERDE MENTA)
      final bgGradient = Paint()
        ..shader = ui.Gradient.linear(
          const Offset(0, 0),
          const Offset(width, height),
          [
            const Color(0xFF0052D4), // Azul eléctrico vivo
            const Color(0xFF7928CA), // Púrpura neón vibrante
            const Color(0xFF00DF89), // Verde menta brillante
          ],
          [0.0, 0.48, 1.0],
        );
      canvas.drawRect(const Rect.fromLTWH(0, 0, width, height), bgGradient);

      // 4. PATRÓN DE STICKERS (LOGO BOXI + EMOJIS DE COMPRAS)
      const double stepX = 145;
      const double stepY = 140;
      int colCount = 0;
      final List<String> iconosFondo = ["🛍️", "⚡", "🎁", "✨", "📦", "🚀"];

      for (double y = 25; y < height + 40; y += stepY) {
        colCount++;
        double shiftX = (colCount % 2 == 0) ? (stepX / 2) : 0;
        int iconIdx = 0;

        for (double x = 15 + shiftX; x < width + 50; x += stepX) {
          iconIdx++;
          bool esIconoBoxi = (iconIdx % 2 == 0) && imgBoxi != null;

          if (esIconoBoxi) {
            canvas.save();
            canvas.translate(x + 28, y + 28);
            canvas.rotate((colCount % 2 == 0 ? 0.20 : -0.20));

            // Sombra
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                const Rect.fromLTWH(-28, -28, 56, 56),
                const Radius.circular(16),
              ),
              Paint()
                ..color = Colors.black.withOpacity(0.20)
                ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
            );

            // Borde blanco de pegatina
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                const Rect.fromLTWH(-29, -29, 58, 58),
                const Radius.circular(16),
              ),
              Paint()..color = Colors.white,
            );

            // Icono Boxi
            canvas.drawImageRect(
              imgBoxi,
              Rect.fromLTWH(
                0,
                0,
                imgBoxi.width.toDouble(),
                imgBoxi.height.toDouble(),
              ),
              const Rect.fromLTWH(-25, -25, 50, 50),
              Paint(),
            );
            canvas.restore();
          } else {
            String emoji =
                iconosFondo[(iconIdx + colCount) % iconosFondo.length];
            final tpEmoji = TextPainter(
              text: TextSpan(
                text: emoji,
                style: TextStyle(
                  fontSize: 34,
                  shadows: [
                    Shadow(
                      color: Colors.black.withOpacity(0.3),
                      blurRadius: 8,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
              ),
              textDirection: TextDirection.ltr,
            )..layout();
            tpEmoji.paint(canvas, Offset(x + 10, y + 10));
          }
        }
      }

      // 5. TARJETA BLANCA COMPACTA (SIN ESPACIO MUERTO ABAJO)
      const double cardW = 730;
      const double cardH =
          860; // 🔥 ALTURA REDUCIDA EXACTA PARA QUE TODO ENCAJE Y NO SOBRE BLANCO
      final cardRect = Rect.fromLTWH(
        (width - cardW) / 2,
        (height - cardH) / 2,
        cardW,
        cardH,
      );

      // Sombra 3D profunda
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          cardRect.shift(const Offset(0, 18)),
          const Radius.circular(42),
        ),
        Paint()
          ..color = Colors.black.withOpacity(0.32)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 40),
      );

      // Superficie blanca
      canvas.drawRRect(
        RRect.fromRectAndRadius(cardRect, const Radius.circular(42)),
        Paint()..color = Colors.white,
      );

      // 6. INSIGNIA SUPERIOR AUMENTADA
      const double pillW = 450; // 👈 Aumentado de 390 a 450
      const double pillH = 54; // 👈 Aumentado de 46 a 54
      final pillRect = Rect.fromLTWH(
        (width - pillW) / 2,
        cardRect.top + 22,
        pillW,
        pillH,
      );

      final pillGradient = Paint()
        ..shader = ui.Gradient.linear(
          Offset(pillRect.left, 0),
          Offset(pillRect.right, 0),
          [const Color(0xFF0052D4), const Color(0xFF7928CA)],
        );
      canvas.drawRRect(
        RRect.fromRectAndRadius(pillRect, const Radius.circular(27)),
        pillGradient,
      );

      final tpPill = TextPainter(
        text: const TextSpan(
          text: "✨ CATÁLOGO OFICIAL ✨",
          style: TextStyle(
            color: Colors.white,
            fontSize:
                21, // 👈 Aumentado de 16.5 a 21 (mucho más legible y llamativo)
            fontWeight: FontWeight.w900,
            letterSpacing: 1.5,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tpPill.paint(
        canvas,
        Offset(
          (width - tpPill.width) / 2,
          cardRect.top + 22 + (pillH - tpPill.height) / 2,
        ),
      );

      // 7. CÓDIGO QR GIGANTE (DE 410px PASÓ A 510px PARA LLENAR EL ANCHO)
      const double qrSize = 510; // 🔥 MUCHO MÁS GRANDE
      final qrPainter = QrPainter(
        data: linkCatalogo,
        version: QrVersions.auto,
        gapless: true,
        color: const Color(
          0xFF0A192F,
        ), // Azul noche profundo para lectura ultra rápida
        emptyColor: Colors.white,
      );

      final double qrX = (width - qrSize) / 2;
      final double qrY = cardRect.top + 88;

      canvas.save();
      canvas.translate(qrX, qrY);
      qrPainter.paint(canvas, const Size(qrSize, qrSize));
      canvas.restore();

      // 8. ESCUDO CENTRAL DEL LOGO CON ANILLO DEGRADADO
      const double badgeSize = 104;
      final Offset badgeCenter = Offset(qrX + qrSize / 2, qrY + qrSize / 2);

      // Sombra
      canvas.drawCircle(
        badgeCenter,
        badgeSize / 2 + 6,
        Paint()
          ..color = Colors.black.withOpacity(0.20)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
      );

      // Base blanca
      canvas.drawCircle(
        badgeCenter,
        badgeSize / 2,
        Paint()..color = Colors.white,
      );

      // Anillo de color degradado
      canvas.drawCircle(
        badgeCenter,
        badgeSize / 2 - 2,
        Paint()
          ..shader = ui.Gradient.linear(
            Offset(badgeCenter.dx - badgeSize, badgeCenter.dy),
            Offset(badgeCenter.dx + badgeSize, badgeCenter.dy),
            [const Color(0xFF0052D4), const Color(0xFF00DF89)],
          )
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.0,
      );

      // Imagen del logo
      const double innerLogoSize = 84;
      final double logoX = badgeCenter.dx - innerLogoSize / 2;
      final double logoY = badgeCenter.dy - innerLogoSize / 2;

      if (imgLogoNegocio != null) {
        canvas.save();
        canvas.clipPath(
          Path()..addOval(
            Rect.fromLTWH(logoX, logoY, innerLogoSize, innerLogoSize),
          ),
        );
        canvas.drawImageRect(
          imgLogoNegocio,
          Rect.fromLTWH(
            0,
            0,
            imgLogoNegocio.width.toDouble(),
            imgLogoNegocio.height.toDouble(),
          ),
          Rect.fromLTWH(logoX, logoY, innerLogoSize, innerLogoSize),
          Paint(),
        );
        canvas.restore();
      } else {
        if (imgBoxi != null) {
          canvas.drawImageRect(
            imgBoxi,
            Rect.fromLTWH(
              0,
              0,
              imgBoxi.width.toDouble(),
              imgBoxi.height.toDouble(),
            ),
            Rect.fromLTWH(
              logoX + 8,
              logoY + 8,
              innerLogoSize - 16,
              innerLogoSize - 16,
            ),
            Paint(),
          );
        }
      }

      // 9. NOMBRE DEL NEGOCIO GIGANTE (TAMAÑO 56)
      final tpName = TextPainter(
        text: TextSpan(
          text: _nombreNegocio.toUpperCase(),
          style: const TextStyle(
            color: Color(0xFF0052D4), // Azul eléctrico potente
            fontSize: 56, // 🔥 LETRAS GIGANTES Y FÁCILES DE LEER
            fontWeight: FontWeight.w900,
            letterSpacing: 2.5,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout(maxWidth: cardW - 40);

      tpName.paint(
        canvas,
        Offset((width - tpName.width) / 2, qrY + qrSize + 18),
      );

      // 10. INSTRUCCIÓN CLARA Y GRANDE (TAMAÑO 24)
      final tpSub = TextPainter(
        text: const TextSpan(
          text: "📸 ¡Escanea con tu cámara y pide aquí! 🚀",
          style: TextStyle(
            color: Color(0xFF7928CA), // Púrpura vivo
            fontSize: 24, // 🔥 TAMAÑO 24 (ANTES 16)
            fontWeight: FontWeight.w900,
            letterSpacing: 0.5,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tpSub.paint(canvas, Offset((width - tpSub.width) / 2, qrY + qrSize + 84));

      // Línea divisoria elegante
      canvas.drawLine(
        Offset(cardRect.left + 70, qrY + qrSize + 124),
        Offset(cardRect.right - 70, qrY + qrSize + 124),
        Paint()
          ..color = const Color(0xFFE2E8F0)
          ..strokeWidth = 2,
      );

      // 11. PIE DE PÁGINA 100% CENTRADO MATEMÁTICAMENTE
      final tpFooter = TextPainter(
        text: const TextSpan(
          text: "Catálogo creado con Boxi · Tu sistema de ventas",
          style: TextStyle(
            color: ui.Color.fromARGB(255, 7, 57, 38), // Verde esmeralda sólido
            fontSize: 19,
            fontWeight: FontWeight.w900,
            letterSpacing: 0.5,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      double footerY = qrY + qrSize + 138;
      double boxiSize = 32;
      double spacing = 10;

      // Medición exacta: Ancho del icono + espacio + ancho real del texto
      double footerTotalW =
          (imgBoxi != null ? (boxiSize + spacing) : 0) + tpFooter.width;
      double footerStartX = (width - footerTotalW) / 2; // Centro perfecto

      if (imgBoxi != null) {
        canvas.drawImageRect(
          imgBoxi,
          Rect.fromLTWH(
            0,
            0,
            imgBoxi.width.toDouble(),
            imgBoxi.height.toDouble(),
          ),
          Rect.fromLTWH(
            footerStartX,
            footerY + (tpFooter.height - boxiSize) / 2,
            boxiSize,
            boxiSize,
          ),
          Paint(),
        );
      }

      double textX = imgBoxi != null
          ? (footerStartX + boxiSize + spacing)
          : footerStartX;
      tpFooter.paint(canvas, Offset(textX, footerY));

      // 12. EXPORTAR Y COMPARTIR
      final picture = recorder.endRecording();
      final img = await picture.toImage(width.toInt(), height.toInt());
      final byteData = await img.toByteData(format: ui.ImageByteFormat.png);

      final tempDir = await getTemporaryDirectory();
      final file = File(
        '${tempDir.path}/catalogo_qr_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(byteData!.buffer.asUint8List(), flush: true);

      if (mounted) Navigator.pop(context);
      await Future.delayed(const Duration(milliseconds: 300));

      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'image/png')],
        text:
            "🛍️ ¡Visita el catálogo online y haz tus pedidos al instante! 👇\n$linkCatalogo",
      );
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Error al generar tarjeta QR: $e")),
        );
      }
    }
  }

  Future<void> _generarYCompartirPdfCatalogo() async {
    if (productos.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("No hay productos activos para el catálogo.")));
      return;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(color: Color(0xFF0D47A1)),
            SizedBox(width: 20),
            Expanded(
              child: Text("Diseñando tu catálogo..."),
            ),
          ],
        ),
      ),
    );

    try {
      final pdf = pw.Document();
      final prefs = await SharedPreferences.getInstance();
      final String nombreNeg = prefs.getString('nombre_negocio') ?? "MI NEGOCIO";

      // 1. Cargar el Logo del Negocio
      pw.MemoryImage? logoPdf;
      if (_logoPath.isNotEmpty) {
        try {
          if (_logoPath.length > 500) {
            logoPdf = pw.MemoryImage(base64Decode(_logoPath));
          } else {
            final file = File(_logoPath);
            if (file.existsSync()) logoPdf = pw.MemoryImage(await file.readAsBytes());
          }
        } catch (_) {}
      }

      // 2a. Extraer datos locales e imágenes de productos comprimidas al vuelo (Built-in Flutter Codecs)
      final db = await DBHelper.instance.database;
      Map<int, pw.MemoryImage> imagenesPdf = {};
      final dbProds = await db.query('productos', columns: ['id', 'foto_path'], where: 'activo = 1');
      
      int contador = 0;
      for (var row in dbProds) {
        int id = row['id'] as int;
        String fotoPath = row['foto_path']?.toString() ?? "";
        
        if (fotoPath.isNotEmpty) {
          try {
            Uint8List? bytes;

            // 🔥 1. PRIORIDAD MÁXIMA OFFLINE: Buscar archivo físico local (Incluso si la base de datos dice "http...")
            String? rutaLocal = _obtenerRutaFisicaLegibleSync(fotoPath);

            if (rutaLocal != null) {
              // La foto está en la carpeta Boxi (Instantáneo, 0 internet)
              bytes = await File(rutaLocal).readAsBytes();
            } else if (fotoPath.startsWith('http')) {
              // 🔥 2. FALLBACK ONLINE: Si no está local, pedimos a Cloudinary la versión liviana de 300px
              String urlLiviana = optimizarUrlCloudinary(fotoPath, width: 300);
              final response = await http.get(Uri.parse(urlLiviana)).timeout(const Duration(seconds: 5));
              if (response.statusCode == 200) {
                bytes = response.bodyBytes;
              }
            } else if (fotoPath.length > 500) {
              // 3. LEGACY: Base 64
              bytes = base64Decode(fotoPath);
            }

            if (bytes != null) {
              // Compresión inteligente para que el PDF no explote la memoria RAM
              final codec = await ui.instantiateImageCodec(bytes, targetWidth: 200);
              final frame = await codec.getNextFrame();
              final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
              if (data != null) {
                imagenesPdf[id] = pw.MemoryImage(data.buffer.asUint8List());
              }
            }
          } catch (_) {
            debugPrint("Error procesando imagen para PDF - ID: $id");
          }
        }
        
        contador++;
        // Pausa de 1 milisegundo cada 5 fotos para que la pantalla "Cargando..." no se congele
        if (contador % 5 == 0) await Future.delayed(const Duration(milliseconds: 1));
      }

      // 2b. Extraer e imágenes de variantes comprimidas al vuelo
      Map<String, pw.MemoryImage> imagenesVariantesPdf = {};
      final dbFotosVar = await db.query('fotos_variantes');
      for (var row in dbFotosVar) {
        int prodId = row['producto_id'] as int;
        int gIdx = row['grupo_index'] as int;
        int oIdx = row['opcion_index'] as int;
        String fotoVarData = row['foto_base64']?.toString() ?? "";
        
        if (fotoVarData.isNotEmpty) {
          try {
            Uint8List? bytesVar;

            // 🔥 1. PRIORIDAD MÁXIMA OFFLINE PARA VARIANTES
            String? rutaLocalVar = _obtenerRutaFisicaLegibleSync(fotoVarData);

            if (rutaLocalVar != null) {
              bytesVar = await File(rutaLocalVar).readAsBytes();
            } else if (fotoVarData.startsWith('http')) {
              // 🔥 2. FALLBACK ONLINE: Versión hiper liviana para miniaturas (100px)
              String urlLivianaVar = optimizarUrlCloudinary(fotoVarData, width: 100);
              final response = await http.get(Uri.parse(urlLivianaVar)).timeout(const Duration(seconds: 5));
              if (response.statusCode == 200) {
                bytesVar = response.bodyBytes;
              }
            } else if (fotoVarData.length > 500) {
              bytesVar = base64Decode(fotoVarData);
            }

            if (bytesVar != null) {
              // Compresión al vuelo para miniaturas
              final codec = await ui.instantiateImageCodec(bytesVar, targetWidth: 40);
              final frame = await codec.getNextFrame();
              final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
              if (data != null) {
                imagenesVariantesPdf["${prodId}_${gIdx}_$oIdx"] = pw.MemoryImage(data.buffer.asUint8List());
              }
            }
          } catch (_) {}
        }
      }

      // 3. Purga absoluta de emojis y caracteres no compatibles
      String limpiarTexto(String texto) {
        return texto
            .replaceAll(RegExp(r'[^a-zA-Z0-9áéíóúÁÉÍÓÚüÜñÑ\s.,;:()\-!?+*@#\/\[\]\$%&]'), '')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
      }

      // 4. Cálculos de cuadrícula optimizados
      const double margenPagina = 22.0; 
      const double espacioEntreCartas = 14.0;
      final double anchoCarta = (PdfPageFormat.a4.width - (margenPagina * 2) - espacioEntreCartas) / 2;

      // 5. Agrupar productos por categorías
      Map<String, List<Map<String, dynamic>>> productosAgrupados = {'_sin_categoria': []};
      for (var cat in categorias) {
        productosAgrupados[cat['nombre']] = [];
      }
      for (var p in productos) {
        String? cat = p['categoria'];
        if (cat != null && productosAgrupados.containsKey(cat)) {
          productosAgrupados[cat]!.add(p);
        } else {
          productosAgrupados['_sin_categoria']!.add(p);
        }
      }

      // 6. Tarjetas de productos en PDF (Con tamaño ampliado y variantes grandes)
      pw.Widget generarTarjetaProductoPdf(Map<String, dynamic> p) {
        double precioOriginal = (p['precio_venta'] as num).toDouble();
        double desc = (p['descuento'] ?? 0).toDouble();
        double precioFinal = precioOriginal - (precioOriginal * (desc / 100));
        
        String nombreLimpio = limpiarTexto(p['nombre'].toString().toUpperCase());
        String descLimpia = limpiarTexto(p['descripcion']?.toString() ?? "");
        
        pw.MemoryImage? imgProv = imagenesPdf[p['id']];

        List<Map<String, dynamic>> gruposVariantes = [];
        if (p['variantes'] != null && p['variantes'].toString().length > 5) {
          try {
            var dec = jsonDecode(p['variantes']);
            if (dec.isNotEmpty && !dec[0].containsKey('grupo')) {
              List<Map<String, dynamic>> opcionesConIndice = [];
              for (int oIdx = 0; oIdx < dec.length; oIdx++) {
                var o = dec[oIdx];
                if ((o['activo'] ?? true) == true) {
                  opcionesConIndice.add({
                    'nombre': o['nombre'],
                    'gIdx': 0,
                    'oIdx': oIdx,
                  });
                }
              }
              if (opcionesConIndice.isNotEmpty) {
                gruposVariantes.add({'grupo': 'Opciones', 'opciones': opcionesConIndice});
              }
            } else {
              for (int gIdx = 0; gIdx < dec.length; gIdx++) {
                var g = dec[gIdx];
                List<Map<String, dynamic>> opcionesConIndice = [];
                var opcionesList = g['opciones'] as List;
                for (int oIdx = 0; oIdx < opcionesList.length; oIdx++) {
                  var o = opcionesList[oIdx];
                  if ((o['activo'] ?? true) == true) {
                    opcionesConIndice.add({
                      'nombre': o['nombre'],
                      'gIdx': gIdx,
                      'oIdx': oIdx,
                    });
                  }
                }
                if (opcionesConIndice.isNotEmpty) {
                  gruposVariantes.add({'grupo': g['grupo'], 'opciones': opcionesConIndice});
                }
              }
            }
          } catch (e) {}
        }

        return pw.Container(
          width: anchoCarta,
          decoration: pw.BoxDecoration(
            color: PdfColors.white,
            borderRadius: const pw.BorderRadius.all(pw.Radius.circular(10)),
            border: pw.Border.all(color: PdfColors.grey300, width: 1),
          ),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Container(
                height: 175, // Imagen grande para máxima visibilidad
                width: double.infinity,
                padding: const pw.EdgeInsets.all(5),
                decoration: const pw.BoxDecoration(
                  color: PdfColors.grey200,
                  borderRadius: pw.BorderRadius.vertical(top: pw.Radius.circular(9)),
                ),
                child: imgProv == null 
                  ? pw.Center(child: pw.Text("SIN IMAGEN", style: const pw.TextStyle(color: PdfColors.grey500, fontSize: 11))) 
                  : pw.Center(child: pw.Image(imgProv, fit: pw.BoxFit.contain)),
              ),
              
              pw.Divider(height: 1, thickness: 1, color: PdfColors.grey300), 

              pw.Container(
                padding: const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      nombreLimpio, 
                      style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 13, color: PdfColors.black), // Título ampliado
                      maxLines: 2
                    ),
                    pw.SizedBox(height: 3),
                    
                    if (descLimpia.isNotEmpty) ...[
                      pw.Text(descLimpia, style: const pw.TextStyle(fontSize: 8.5, color: PdfColors.grey700), maxLines: 2),
                      pw.SizedBox(height: 4),
                    ] else ...[
                      pw.SizedBox(height: 3),
                    ],

                    if (gruposVariantes.isNotEmpty) ...[
                      ...gruposVariantes.map((g) {
                        String nombreGrupo = g['grupo'].toString().trim();
                        String labelGrupo = (nombreGrupo.toLowerCase() == 'opciones' || nombreGrupo.isEmpty)
                            ? "Disponibles:"
                            : "Disponible en ${limpiarTexto(nombreGrupo)}:";

                        return pw.Column(
                          crossAxisAlignment: pw.CrossAxisAlignment.start,
                          children: [
                            pw.Text(
                              labelGrupo,
                              style: pw.TextStyle(fontSize: 7.5, fontWeight: pw.FontWeight.bold, color: PdfColors.grey600)
                            ),
                            pw.SizedBox(height: 3),
                            pw.Wrap(
                              spacing: 5,
                              runSpacing: 5,
                              children: (g['opciones'] as List).map((o) {
                                int gIndex = o['gIdx'];
                                int oIndex = o['oIdx'];
                                pw.MemoryImage? imgVar = imagenesVariantesPdf["${p['id']}_${gIndex}_$oIndex"];

                                return pw.Container(
                                  padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: pw.BoxDecoration(
                                    color: PdfColors.grey100,
                                    border: pw.Border.all(color: PdfColors.grey300),
                                    borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4))
                                  ),
                                  child: pw.Row(
                                    mainAxisSize: pw.MainAxisSize.min,
                                    children: [
                                      if (imgVar != null) ...[
                                        pw.Container(
                                          width: 22, // Variante redonda grande
                                          height: 22,
                                          margin: const pw.EdgeInsets.only(right: 4),
                                          child: pw.ClipOval(
                                            child: pw.Image(imgVar, fit: pw.BoxFit.cover),
                                          ),
                                        ),
                                      ],
                                      pw.Text(
                                        limpiarTexto(o['nombre'].toString()), 
                                        style: pw.TextStyle(fontSize: 9.5, color: PdfColors.grey800, fontWeight: pw.FontWeight.bold) // Texto de variante ampliado
                                      )
                                    ]
                                  )
                                );
                              }).toList()
                            ),
                            pw.SizedBox(height: 4),
                          ]
                        );
                      }).toList(),
                    ],
                    
                    pw.SizedBox(height: 4),
                    
                    if (desc > 0) ...[
                      pw.Row(
                        children: [
                          pw.Text("\$${precioOriginal.toStringAsFixed(0)}", style: const pw.TextStyle(fontSize: 9.5, color: PdfColors.red, decoration: pw.TextDecoration.lineThrough)),
                          pw.SizedBox(width: 4),
                          pw.Container(
                            padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                            decoration: const pw.BoxDecoration(color: PdfColors.red, borderRadius: pw.BorderRadius.all(pw.Radius.circular(3))),
                            child: pw.Text("-$desc%", style: pw.TextStyle(color: PdfColors.white, fontSize: 7.5, fontWeight: pw.FontWeight.bold))
                          ),
                        ]
                      ),
                      pw.SizedBox(height: 1),
                    ],
                    pw.Text("\$${precioFinal.toStringAsFixed(0)}", style: pw.TextStyle(fontSize: 17, fontWeight: pw.FontWeight.bold, color: PdfColors.green700)), // Precio final destacado
                  ]
                )
              )
            ]
          )
        );
      }

      // 8. Construcción del PDF con control de títulos huérfanos mediante filas de tabla
      pdf.addPage(
        pw.MultiPage(
          pageFormat: PdfPageFormat.a4,
          margin: const pw.EdgeInsets.all(margenPagina),
          header: (context) => pw.Container(
            padding: const pw.EdgeInsets.only(bottom: 10),
            margin: const pw.EdgeInsets.only(bottom: 15),
            decoration: const pw.BoxDecoration(
              border: pw.Border(bottom: pw.BorderSide(color: PdfColors.blue900, width: 2))
            ),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.center,
              children: [
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text("CATÁLOGO DE PRODUCTOS", style: pw.TextStyle(fontSize: 21, fontWeight: pw.FontWeight.bold, color: PdfColors.blue900)),
                    pw.SizedBox(height: 2),
                    pw.Text(limpiarTexto(nombreNeg).toUpperCase(), style: pw.TextStyle(fontSize: 12, color: PdfColors.grey700)),
                  ]
                ),
                if (logoPdf != null)
                  pw.Container(
                    width: 42, height: 42,
                    decoration: pw.BoxDecoration(
                      shape: pw.BoxShape.circle,
                      image: pw.DecorationImage(image: logoPdf, fit: pw.BoxFit.cover)
                    )
                  )
              ]
            )
          ),
          footer: (context) => pw.Column(
            mainAxisSize: pw.MainAxisSize.min,
            children: [
              pw.Divider(color: PdfColors.grey300, thickness: 1),
              pw.SizedBox(height: 5),
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.UrlLink(
                    destination: "https://play.google.com/store/apps/details?id=com.andres074.boxi",
                    child: pw.Row(
                      children: [
                        pw.Text("Creado con ", style: const pw.TextStyle(color: PdfColors.grey600, fontSize: 10)),
                        pw.Text("Boxi", style: pw.TextStyle(color: PdfColors.blue, fontSize: 10, fontWeight: pw.FontWeight.bold)),
                        pw.Text(" - Descarga aquí", style: const pw.TextStyle(color: PdfColors.blueAccent, fontSize: 10, decoration: pw.TextDecoration.underline)),
                      ]
                    )
                  ),
                  pw.Text('Página ${context.pageNumber} de ${context.pagesCount}', style: const pw.TextStyle(color: PdfColors.grey, fontSize: 10))
                ]
              )
            ]
          ),
          build: (context) {
            List<pw.Widget> contenidoCatalog = [];
            bool tieneCategorias = categorias.isNotEmpty;

            // Secciones con productos por categoría
            for (var cat in categorias) {
              String nombreCat = cat['nombre'];
              List<Map<String, dynamic>> productosDeCat = productosAgrupados[nombreCat] ?? [];
              
              if (productosDeCat.isNotEmpty) {
                // Separamos los primeros 2 productos (primera fila)
                List<Map<String, dynamic>> primeraFila = productosDeCat.take(2).toList();
                List<Map<String, dynamic>> restoProductos = productosDeCat.skip(2).toList();

                // Usamos un Table con un TableRow para evitar la separación entre el título y la primera fila
                contenidoCatalog.add(
                  pw.Table(
                    children: [
                      pw.TableRow(
                        children: [
                          pw.Column(
                            crossAxisAlignment: pw.CrossAxisAlignment.start,
                            children: [
                              // Título de Categoría
                              pw.Container(
                                margin: const pw.EdgeInsets.only(top: 20, bottom: 10),
                                width: double.infinity,
                                decoration: const pw.BoxDecoration(
                                  border: pw.Border(
                                    left: pw.BorderSide(color: PdfColors.blue900, width: 4),
                                  ),
                                ),
                                padding: const pw.EdgeInsets.only(left: 10),
                                child: pw.Column(
                                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                                  children: [
                                    pw.Text(
                                      limpiarTexto(nombreCat).toUpperCase(),
                                      style: pw.TextStyle(
                                        fontSize: 14, 
                                        fontWeight: pw.FontWeight.bold, 
                                        color: PdfColors.blue900,
                                        letterSpacing: 1.0,
                                      ),
                                    ),
                                    pw.Container(
                                      margin: const pw.EdgeInsets.only(top: 3),
                                      height: 1.5,
                                      width: 40,
                                      color: PdfColors.blue300,
                                    )
                                  ]
                                )
                              ),
                              // Primera fila de productos anclados al título
                              pw.Row(
                                crossAxisAlignment: pw.CrossAxisAlignment.start,
                                children: [
                                  generarTarjetaProductoPdf(primeraFila[0]),
                                  if (primeraFila.length > 1) ...[
                                    pw.SizedBox(width: espacioEntreCartas),
                                    generarTarjetaProductoPdf(primeraFila[1]),
                                  ]
                                ]
                              ),
                            ]
                          )
                        ]
                      )
                    ]
                  )
                );

                // El resto de los productos se agregan en filas estructuradas de 2
                if (restoProductos.isNotEmpty) {
                  contenidoCatalog.add(pw.SizedBox(height: espacioEntreCartas));
                  for (int i = 0; i < restoProductos.length; i += 2) {
                    var item1 = restoProductos[i];
                    var item2 = (i + 1 < restoProductos.length) ? restoProductos[i + 1] : null;

                    contenidoCatalog.add(
                      pw.Row(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          generarTarjetaProductoPdf(item1),
                          if (item2 != null) ...[
                            pw.SizedBox(width: espacioEntreCartas),
                            generarTarjetaProductoPdf(item2),
                          ] else ...[
                            pw.SizedBox(width: anchoCarta), 
                          ]
                        ]
                      )
                    );

                    if (i + 2 < restoProductos.length) {
                      contenidoCatalog.add(pw.SizedBox(height: espacioEntreCartas));
                    }
                  }
                }
              }
            }

            // Sección de otros productos sin categoría asignada
            List<Map<String, dynamic>> sinCatList = productosAgrupados['_sin_categoria'] ?? [];
            if (sinCatList.isNotEmpty) {
              if (tieneCategorias) {
                List<Map<String, dynamic>> primeraFila = sinCatList.take(2).toList();
                List<Map<String, dynamic>> restoProductos = sinCatList.skip(2).toList();

                contenidoCatalog.add(
                  pw.Table(
                    children: [
                      pw.TableRow(
                        children: [
                          pw.Column(
                            crossAxisAlignment: pw.CrossAxisAlignment.start,
                            children: [
                              // Título OTROS PRODUCTOS
                              pw.Container(
                                margin: const pw.EdgeInsets.only(top: 20, bottom: 10),
                                width: double.infinity,
                                decoration: const pw.BoxDecoration(
                                  border: pw.Border(
                                    left: pw.BorderSide(color: PdfColors.grey800, width: 4),
                                  ),
                                ),
                                padding: const pw.EdgeInsets.only(left: 10),
                                child: pw.Column(
                                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                                  children: [
                                    pw.Text(
                                      "OTROS PRODUCTOS",
                                      style: pw.TextStyle(
                                        fontSize: 14, 
                                        fontWeight: pw.FontWeight.bold, 
                                        color: PdfColors.black,
                                        letterSpacing: 1.0,
                                      ),
                                    ),
                                    pw.Container(
                                      margin: const pw.EdgeInsets.only(top: 3),
                                      height: 1.5,
                                      width: 40,
                                      color: PdfColors.grey500,
                                    )
                                  ]
                                )
                              ),
                              // Primera fila anclada
                              pw.Row(
                                crossAxisAlignment: pw.CrossAxisAlignment.start,
                                children: [
                                  generarTarjetaProductoPdf(primeraFila[0]),
                                  if (primeraFila.length > 1) ...[
                                    pw.SizedBox(width: espacioEntreCartas),
                                    generarTarjetaProductoPdf(primeraFila[1]),
                                  ]
                                ]
                              ),
                            ]
                          )
                        ]
                      )
                    ]
                  )
                );

                if (restoProductos.isNotEmpty) {
                  contenidoCatalog.add(pw.SizedBox(height: espacioEntreCartas));
                  for (int i = 0; i < restoProductos.length; i += 2) {
                    var item1 = restoProductos[i];
                    var item2 = (i + 1 < restoProductos.length) ? restoProductos[i + 1] : null;

                    contenidoCatalog.add(
                      pw.Row(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          generarTarjetaProductoPdf(item1),
                          if (item2 != null) ...[
                            pw.SizedBox(width: espacioEntreCartas),
                            generarTarjetaProductoPdf(item2),
                          ] else ...[
                            pw.SizedBox(width: anchoCarta),
                          ]
                        ]
                      )
                    );

                    if (i + 2 < restoProductos.length) {
                      contenidoCatalog.add(pw.SizedBox(height: espacioEntreCartas));
                    }
                  }
                }
              } else {
                // Si no hay categorías en la app, todo va directo
                for (int i = 0; i < sinCatList.length; i += 2) {
                  var item1 = sinCatList[i];
                  var item2 = (i + 1 < sinCatList.length) ? sinCatList[i + 1] : null;

                  contenidoCatalog.add(
                    pw.Row(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        generarTarjetaProductoPdf(item1),
                        if (item2 != null) ...[
                          pw.SizedBox(width: espacioEntreCartas),
                          generarTarjetaProductoPdf(item2),
                        ] else ...[
                          pw.SizedBox(width: anchoCarta),
                        ]
                      ]
                    )
                  );

                  if (i + 2 < sinCatList.length) {
                    contenidoCatalog.add(pw.SizedBox(height: espacioEntreCartas));
                  }
                }
              }
            }

            return contenidoCatalog;
          }
        )
      );

      final output = await getTemporaryDirectory();
      final file = File("${output.path}/Catalogo_$nombreNeg.pdf");
      await file.writeAsBytes(await pdf.save());

      if (mounted) Navigator.pop(context);

      await Share.shareXFiles([XFile(file.path)], text: '📦 Aquí tienes nuestro catálogo de productos.');

      if (!_esPremium && mounted) {
        ServicioAnuncios.mostrarAnuncioIntersticial(() {});
      }

    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text("Error al generar PDF: $e")));
      }
    }
  }

  void _aplicarFiltro() {
    setState(() {
      if (_estaBuscando && _searchCtrl.text.trim().isNotEmpty) {
        String query = _searchCtrl.text.trim().toLowerCase();
        filtrados = productos.where((p) {
          // 1. Coincidencia en Nombre del Producto
          String nombre = (p['nombre'] ?? '').toString().toLowerCase();
          if (nombre.contains(query)) return true;

          // 2. Coincidencia en Nombre de Opciones de Variantes
          String varStr = p['variantes']?.toString() ?? "";
          if (varStr.length > 5) {
            try {
              var dec = jsonDecode(varStr);
              if (dec is List) {
                for (var g in dec) {
                  if (g is Map) {
                    List opciones = (g['opciones'] is List) ? g['opciones'] : [];
                    for (var o in opciones) {
                      if (o is Map) {
                        String opcNom = (o['nombre'] ?? '').toString().trim().toLowerCase();
                        if (opcNom.isNotEmpty && opcNom.contains(query)) {
                          return true;
                        }
                      }
                    }
                  }
                }
              }
            } catch (_) {}
          }

          return false;
        }).toList();
      } else {
        filtrados = productos;
      }
    });
  }

  Future<void> _cambiarLogo() async {
    if (_procesandoImagen) return;
    if (!_esPremium) {
      Navigator.push(
          context, MaterialPageRoute(builder: (_) => const PantallaPremium()));
      return;
    }
    setState(() => _procesandoImagen = true);
    try {
      await Permission.photos.request();
      final XFile? image = await ImagePicker().pickImage(
          source: ImageSource.gallery,
          maxWidth: 400,
          maxHeight: 400,
          imageQuality: 70);
      if (image != null) {
        // 🔥 SUBIMOS EL LOGO A CLOUDINARY PARA QUE SEA LIVIANO Y SE VEA EN LA WEB
        String logoUrl = await ServicioNube.subirImagenACloudinary(image.path);

        if (logoUrl.isNotEmpty) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('logo_path', logoUrl);
          setState(() {
            _logoPath = logoUrl;
            _logoImageCached = NetworkImage(logoUrl); // Caché en red
          });
          
          if (FirebaseAuth.instance.currentUser != null) {
            await ServicioNube.actualizarPerfilNegocioNube(_nombreNegocio, logoUrl);
          }
          
          // Recompilar catálogo web con el nuevo logo de Cloudinary
          await ServicioNube.compilarYSubirCatalogoRTDB();
          _cargar();
        }
      }
    } finally {
      setState(() => _procesandoImagen = false);
    }
  }

  void _gestionarCierreSesion() {
    if (_esPremium) {
      _confirmarSalidaFinal();
    } else {
      _mostrarAdvertenciaOffline();
    }
  }

  void _mostrarAdvertenciaOffline() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF041E42),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: Colors.orangeAccent, width: 2)),
        title: const Row(children: [
          Icon(Icons.warning_amber_rounded, color: Colors.orangeAccent),
          SizedBox(width: 10),
          Text("¡DATOS EN PELIGRO!",
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.bold))
        ]),
        content: const Text(
            "Tus datos NO están en la nube. Si cierras sesión ahora, perderás tu inventario permanentemente.",
            style: TextStyle(color: Colors.white70, fontSize: 13)),
        actions: [
          ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.teal,
                  minimumSize: const Size(double.infinity, 40)),
              onPressed: () {
                Navigator.pop(ctx);
                ServicioRespaldo.exportarBaseDeDatos(context);
              },
              icon: const Icon(Icons.download, color: Colors.white, size: 18),
              label: const Text("CREAR COPIA LOCAL",
                  style: TextStyle(color: Colors.white, fontSize: 11))),
          const SizedBox(height: 8),
          ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.amberAccent,
                  minimumSize: const Size(double.infinity, 40)),
              onPressed: () {
                Navigator.pop(ctx);
                Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const PantallaPremium()));
              },
              icon: const Icon(Icons.stars, color: Colors.black, size: 18),
              label: const Text("SUBIR A PRO (NUBE) 👑",
                  style: TextStyle(
                      color: Colors.black,
                      fontSize: 11,
                      fontWeight: FontWeight.bold))),
          const Divider(color: Colors.white12),
          TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _confirmarSalidaFinal();
              },
              child: const Text("SALIR Y BORRAR TODO",
                  style: TextStyle(color: Colors.redAccent, fontSize: 11))),
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text("CANCELAR",
                  style: TextStyle(color: Colors.white38, fontSize: 11))),
        ],
      ),
    );
  }

  void _confirmarSalidaFinal() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A1A),
        title: const Text("¿Cerrar Sesión?", style: TextStyle(color: Colors.white)),
        content: Text(
            _esPremium
                ? "Tu sesión se cerrará, pero tus datos quedarán guardados en este celular para un acceso rápido."
                : "Al cerrar sesión, tus datos locales se borrarán por seguridad.",
            style: const TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text("CANCELAR")),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () async {
              // 1. Cierra el diálogo de confirmación de inmediato
              Navigator.pop(ctx);

              if (!mounted) return;

              // 2. Muestra un indicador de carga limpio mientras destruye datos
              showDialog(
                context: context,
                barrierDismissible: false,
                builder: (_) => const PopScope(
                  canPop: false,
                  child: Center(
                    child: CircularProgressIndicator(color: Colors.redAccent),
                  ),
                ),
              );

              try {
                final user = FirebaseAuth.instance.currentUser;
                final String? uid = user?.uid;

                PaintingBinding.instance.imageCache.clear();
                PaintingBinding.instance.imageCache.clearLiveImages();

                await ServicioAuth.cerrarSesion();
                await Future.delayed(const Duration(milliseconds: 300));

                final prefs = await SharedPreferences.getInstance();

                if (uid != null) {
                  await prefs.remove("descarga_completa_$uid");
                  await prefs.remove("primera_carga_completada_$uid");
                  await prefs.remove('ultima_mod_productos_local_$uid');
                  await prefs.remove('ultima_mod_pedidos_local_$uid');
                  await prefs.remove('ultima_mod_categorias_local_$uid');
                }
                await prefs.remove('pending_fidelidad_token');
                await prefs.remove('admin_password');
                await prefs.remove('admin_pregunta');
                await prefs.remove('admin_respuesta');
                await prefs.remove('admin_biometria_activa');
                await prefs.remove('migracion_definitiva_completa_v6');
                await prefs.remove('datos_descargados');
                PantallaBienvenida.resetearPrimeraCarga();

                try {
                  await DBHelper.instance.limpiarTablas();
                } catch (e) {
                  debugPrint("Error limpiando BD local: $e");
                }

                try {
                  String pathBoxi = prefs.getString('local_boxi_path') ?? "/storage/emulated/0/Pictures/Boxi";
                  
                  Future<void> aniquilarCarpeta(Directory dir) async {
                    if (!await dir.exists()) return;
                    try {
                      final List<FileSystemEntity> entidades = dir.listSync(recursive: true);
                      for (FileSystemEntity entity in entidades) {
                        if (entity is File) {
                          try { await entity.delete(); } catch (_) {}
                        }
                      }
                      try { await dir.delete(recursive: true); } catch (_) {}
                    } catch (_) {}
                  }

                  await aniquilarCarpeta(Directory(pathBoxi));
                  await aniquilarCarpeta(Directory('/storage/emulated/0/Pictures/Boxi'));
                  
                  final appDir = await getApplicationDocumentsDirectory();
                  await aniquilarCarpeta(Directory('${appDir.path}/Boxi'));
                } catch (e) {
                  debugPrint("Error eliminando carpetas: $e");
                }
              } catch (e) {
                debugPrint("Error al cerrar sesión: $e");
              }

              // 3. Reinicia la Pantalla de Bienvenida de forma limpia y sin crasheos
              if (mounted) {
                Navigator.pushAndRemoveUntil(
                  context,
                  MaterialPageRoute(builder: (_) => const PantallaBienvenida()),
                  (route) => false,
                );
              }
            },
            child: const Text("SÍ, SALIR", style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _actualizarCarrito(Map<String, dynamic> p, int cambio,
      {String? cartId, Map<String, dynamic>? variantData}) {
    setState(() {
      String uniqueId = cartId ?? p['id'].toString();
      int idx = carrito.indexWhere(
          (i) => (i['cart_id'] ?? i['id'].toString()) == uniqueId);
      if (idx == -1 && cambio > 0) {
        carrito.add({
          ...p,
          'cart_id': uniqueId,
          'cantidad': cambio,
          if (variantData != null) ...variantData
        });
      } else if (idx != -1) {
        carrito[idx]['cantidad'] += cambio;
        if (carrito[idx]['cantidad'] <= 0) carrito.removeAt(idx);
      }
    });
  }

  Future<bool> _confirmarRegresoBienvenida() async {
    bool salir = false;
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("¿Volver al Inicio?"),
        content: const Text("Se guardará tu carrito actual."),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text("CANCELAR")),
          ElevatedButton(
              onPressed: () {
                salir = true;
                Navigator.pop(ctx);
              },
              child: const Text("SÍ, VOLVER")),
        ],
      ),
    );
    return salir;
  }

  Future<void> _moverProductoACategoria(int productoId, String? nuevaCategoria) async {
    final db = await DBHelper.instance.database;
    await db.update('productos', {'categoria': nuevaCategoria}, where: 'id = ?', whereArgs: [productoId]);

    if (_esPremium) {
      await ServicioNube.compilarYSubirCatalogoRTDB();
    }
    _cargar();
  }

  Future<void> _cambiarEstadoCategoria(int idCat, bool activo) async {
    final db = await DBHelper.instance.database;
    int val = activo ? 1 : 0;
    await db.update('categorias', {'activo': val, 'ultima_modificacion': DateTime.now().toIso8601String()}, where: 'id = ?', whereArgs: [idCat]);

    if (_esPremium) {
      await ServicioNube.compilarYSubirCatalogoRTDB();
    }
    _cargar();
  }

  Future<void> _eliminarCategoria(int idCat, String nombreCat) async {
    final db = await DBHelper.instance.database;
    await db.delete('categorias', where: 'id = ?', whereArgs: [idCat]);
    await db.rawUpdate('UPDATE productos SET categoria = NULL WHERE categoria = ?', [nombreCat]);

    if (_esPremium) {
      await ServicioNube.compilarYSubirCatalogoRTDB();
    }
    _cargar();
  }

  Future<void> _guardarOrdenCategorias() async {
    final db = await DBHelper.instance.database;
    Batch batch = db.batch();
    for (int i = 0; i < categorias.length; i++) {
      categorias[i]['orden'] = i;
      batch.update('categorias', {'orden': i}, where: 'id = ?', whereArgs: [categorias[i]['id']]);
    }
    await batch.commit(noResult: true);
    
    if (_esPremium) {
      await ServicioNube.compilarYSubirCatalogoRTDB();
    }
  }

  void _confirmarSacarDeCategoria(Map<String, dynamic> p) {
    String? catNombre = p['categoria'];
    if (catNombre == null) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(context).cardColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
        title: const Text("Sacar de categoría", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        content: Text("¿Deseas sacar el producto \"${p['nombre']}\" de la categoría \"$catNombre\"?"),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx), 
            child: const Text("CANCELAR", style: TextStyle(color: Colors.grey))
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
            onPressed: () {
              Navigator.pop(ctx);
              _moverProductoACategoria(p['id'], null); // Pasa la categoría a nulo (Sin categoría)
            },
            child: const Text("SÍ, SACAR", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          )
        ],
      )
    );
  }

  void _mostrarDialogoAnadirProductosExistentes(String categoriaNombre) {
    List<int> seleccionados = []; // 🔥 Todo deseleccionado por defecto
    TextEditingController searchCtrl = TextEditingController();
    String busqueda = "";

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateDialog) {
          final isOscuro = Theme.of(context).brightness == Brightness.dark;
          
          // 🛡️ Nombres de categorías válidas en minúsculas y sin espacios
          final Set<String> catsValidas = categorias
              .map((c) => c['nombre'].toString().trim().toLowerCase())
              .toSet();

          // Filtrar productos: sin categoría, con categoría vacía o huérfana que coincida con la búsqueda
          final prodsDisponibles = productos.where((p) {
            String? c = p['categoria']?.toString().trim();
            bool sinCat =
                c == null ||
                c.isEmpty ||
                c == 'null' ||
                !catsValidas.contains(c.toLowerCase());
            bool coincideBusqueda = p['nombre']
                .toString()
                .toLowerCase()
                .contains(busqueda.toLowerCase());
            return sinCat && coincideBusqueda;
          }).toList();

          return AlertDialog(
            backgroundColor: Theme.of(context).cardColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
            contentPadding: const EdgeInsets.all(20),
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text("Añadir a $categoriaNombre", style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 18)),
                const SizedBox(height: 15),
                // 🔥 BARRA DE BÚSQUEDA MODERNA
                TextField(
                  controller: searchCtrl,
                  onChanged: (v) => setStateDialog(() => busqueda = v),
                  style: TextStyle(fontSize: 14, color: isOscuro ? Colors.white : Colors.black),
                  decoration: InputDecoration(
                    hintText: "Buscar producto...",
                    hintStyle: const TextStyle(fontSize: 14, color: Colors.grey),
                    prefixIcon: const Icon(Icons.search, color: Colors.grey),
                    suffixIcon: busqueda.isNotEmpty 
                      ? IconButton(
                          icon: const Icon(Icons.close, size: 18, color: Colors.grey),
                          onPressed: () {
                            searchCtrl.clear();
                            setStateDialog(() => busqueda = "");
                          },
                        ) 
                      : null,
                    filled: true,
                    fillColor: isOscuro ? Colors.white.withOpacity(0.05) : Colors.grey.shade100,
                    contentPadding: const EdgeInsets.symmetric(vertical: 0),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(15),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              // Limitamos la altura para que el teclado no colapse el modal
              height: MediaQuery.of(context).size.height * 0.45, 
              child: prodsDisponibles.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.inventory_2_outlined, size: 50, color: Colors.grey.shade400),
                          const SizedBox(height: 10),
                          Text(
                            busqueda.isNotEmpty ? "No se encontraron coincidencias" : "No hay productos disponibles para añadir.", 
                            textAlign: TextAlign.center, 
                            style: const TextStyle(color: Colors.grey, fontSize: 13)
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      shrinkWrap: true,
                      itemCount: prodsDisponibles.length,
                      itemBuilder: (context, idx) {
                        final p = prodsDisponibles[idx];
                        final isSel = seleccionados.contains(p['id']);
                        final String fotoPath = p['foto_path']?.toString() ?? "";
                        final double precioVenta = (p['precio_venta'] as num).toDouble();

                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          decoration: BoxDecoration(
                            color: isSel 
                                ? (isOscuro ? Colors.cyanAccent.withOpacity(0.1) : Colors.blue.withOpacity(0.05))
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(15),
                            border: Border.all(
                              color: isSel 
                                  ? (isOscuro ? Colors.cyanAccent : Colors.blue) 
                                  : (isOscuro ? Colors.white10 : Colors.grey.shade200)
                            )
                          ),
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            onTap: () {
                              setStateDialog(() {
                                if (isSel) {
                                  seleccionados.remove(p['id']);
                                } else {
                                  seleccionados.add(p['id']);
                                }
                              });
                            },
                            // 🔥 MINIATURA 100% LOCAL PRIMERO
                            leading: Container(
                              width: 45, height: 45,
                              decoration: BoxDecoration(
                                color: isOscuro ? Colors.black26 : Colors.grey.shade100,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: () {
                                if (fotoPath.isEmpty) return const Icon(Icons.image, color: Colors.grey, size: 20);

                                // 1. PRIORIDAD 100% LOCAL (Busca en el disco duro del celular, 0 internet)
                                String? rutaLegible = _obtenerRutaFisicaLegibleSync(fotoPath);
                                
                                if (rutaLegible != null) {
                                  // La foto existe localmente, la mostramos directo de la memoria
                                  return Image.file(File(rutaLegible), fit: BoxFit.cover, gaplessPlayback: true);
                                }
                                
                                // 2. SOLO ENTRA AQUÍ SI LA FOTO NO EXISTE LOCALMENTE (se borró la carpeta Boxi o es celular nuevo)
                                if (fotoPath.startsWith('http')) {
                                  // La mandamos a descargar en segundo plano a la carpeta Boxi para que la próxima vez sea 100% local
                                  ServicioNube.descargarFotoIndividualEnSegundoPlano(fotoPath, _localBoxiPath);
                                  
                                  // Mientras se descarga de fondo, mostramos una miniatura temporal super liviana para no gastar tus datos de Cloudinary
                                  String urlLiviana = optimizarUrlCloudinary(fotoPath, width: 100);
                                  return Image.network(urlLiviana, fit: BoxFit.cover, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, size: 20));
                                }
                                
                                // 3. Si es de los usuarios gratis antiguos (Base64)
                                if (fotoPath.length > 500) {
                                  return Image.memory(base64Decode(fotoPath), fit: BoxFit.cover, gaplessPlayback: true);
                                }
                                
                                return const Icon(Icons.broken_image, size: 20);
                              }()
                            ),
                            title: Text(
                              p['nombre'], 
                              style: TextStyle(fontSize: 13, fontWeight: isSel ? FontWeight.bold : FontWeight.w600),
                              maxLines: 2, overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              "\$${precioVenta.toStringAsFixed(0)}", 
                              style: TextStyle(fontSize: 11, color: isOscuro ? Colors.greenAccent : Colors.green, fontWeight: FontWeight.bold)
                            ),
                            trailing: Checkbox(
                              activeColor: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1),
                              checkColor: isOscuro ? Colors.black : Colors.white,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                              value: isSel,
                              onChanged: (val) {
                                setStateDialog(() {
                                  if (val == true) seleccionados.add(p['id']);
                                  else seleccionados.remove(p['id']);
                                });
                              },
                            ),
                          ),
                        );
                      },
                    ),
            ),
            actionsPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx), 
                child: const Text("CANCELAR", style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold))
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: isOscuro ? Colors.cyanAccent.shade700 : const Color(0xFF0D47A1), 
                  foregroundColor: isOscuro ? Colors.black : Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12)
                ),
                onPressed: seleccionados.isEmpty ? null : () async {
                  Navigator.pop(ctx);
                  final db = await DBHelper.instance.database;
                  
                  // Mostrar un indicador de carga si son muchos
                  if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Añadiendo productos..."), duration: Duration(milliseconds: 500)));

                  Batch batchLocal = db.batch();
                  for (int pid in seleccionados) {
                    batchLocal.update('productos', {'categoria': categoriaNombre}, where: 'id = ?', whereArgs: [pid]);
                  }
                  await batchLocal.commit(noResult: true);

                  if (_esPremium) {
                    await ServicioNube.compilarYSubirCatalogoRTDB();
                  }
                  _cargar(); // Refresca la pantalla principal
                },
                // 🔥 INDICADOR DE CANTIDAD DINÁMICO
                child: Text(
                  seleccionados.isEmpty ? "AÑADIR" : "AÑADIR (${seleccionados.length})", 
                  style: const TextStyle(fontWeight: FontWeight.w900)
                ),
              ),
            ],
          );
        }
      )
    );
  }

  void _mostrarModalCrearCategoria({Map<String, dynamic>? categoriaAEditar}) {
    TextEditingController nombreCtrl = TextEditingController(text: categoriaAEditar != null ? categoriaAEditar['nombre'] : "");
    List<int> prodsSeleccionados = [];

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateDialog) {
          final isOscuro = Theme.of(context).brightness == Brightness.dark;
          final Set<String> catsValidas = categorias
              .map((c) => c['nombre'].toString().trim().toLowerCase())
              .toSet();
          final prodsDisponibles = productos.where((p) {
            String? c = p['categoria']?.toString().trim();
            return c == null ||
                c.isEmpty ||
                c == 'null' ||
                !catsValidas.contains(c.toLowerCase());
          }).toList();

          return AlertDialog(
            backgroundColor: Theme.of(context).cardColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
            title: Text(categoriaAEditar == null ? "Crear Categoría" : "Editar Categoría", style: const TextStyle(fontWeight: FontWeight.bold)),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: nombreCtrl,
                    autofocus: true,
                    style: TextStyle(color: isOscuro ? Colors.white : Colors.black),
                    decoration: InputDecoration(
                      labelText: "Nombre de la categoría",
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10))
                    ),
                  ),
                  const SizedBox(height: 15),
                  if (categoriaAEditar == null) ...[
                    const Align(alignment: Alignment.centerLeft, child: Text("Añadir productos a esta categoría:", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12))),
                    const SizedBox(height: 10),
                    Flexible(
                      child: SizedBox(
                        height: MediaQuery.of(context).size.height * 0.4,
                        child: prodsDisponibles.isEmpty
                            ? const Center(child: Text("No hay productos sin categoría disponibles.", style: TextStyle(color: Colors.grey, fontSize: 12)))
                            : ListView.builder(
                                shrinkWrap: true,
                                itemCount: prodsDisponibles.length,
                                itemBuilder: (context, idx) {
                                  final p = prodsDisponibles[idx];
                                  final isSel = prodsSeleccionados.contains(p['id']);
                                  final String fotoPath = p['foto_path']?.toString() ?? "";
                                  final double precioVenta = (p['precio_venta'] as num).toDouble();

                                  return Container(
                                    margin: const EdgeInsets.only(bottom: 8),
                                    decoration: BoxDecoration(
                                      color: isSel 
                                          ? (isOscuro ? Colors.cyanAccent.withOpacity(0.1) : Colors.blue.withOpacity(0.05))
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(15),
                                      border: Border.all(
                                        color: isSel 
                                            ? (isOscuro ? Colors.cyanAccent : Colors.blue) 
                                            : (isOscuro ? Colors.white10 : Colors.grey.shade200)
                                      )
                                    ),
                                    child: ListTile(
                                      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                      onTap: () {
                                        setStateDialog(() {
                                          if (isSel) {
                                            prodsSeleccionados.remove(p['id']);
                                          } else {
                                            prodsSeleccionados.add(p['id']);
                                          }
                                        });
                                      },
                                      leading: Container(
                                        width: 45, 
                                        height: 45,
                                        decoration: BoxDecoration(
                                          color: isOscuro ? Colors.black26 : Colors.grey.shade100,
                                          borderRadius: BorderRadius.circular(10),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: () {
                                          if (fotoPath.isEmpty) return const Icon(Icons.image, color: Colors.grey, size: 20);
                                          String? rutaLegible = _obtenerRutaFisicaLegibleSync(fotoPath);
                                          if (rutaLegible != null) {
                                            return Image.file(File(rutaLegible), fit: BoxFit.cover, gaplessPlayback: true);
                                          }
                                          if (!fotoPath.startsWith('http') && fotoPath.length <= 500 && File(fotoPath).existsSync()) {
                                            return Image.file(File(fotoPath), fit: BoxFit.cover, gaplessPlayback: true);
                                          }
                                          if (fotoPath.length > 500) {
                                            return Image.memory(base64Decode(fotoPath), fit: BoxFit.cover, gaplessPlayback: true);
                                          }
                                          if (fotoPath.startsWith('http')) {
                                            String urlLiviana = optimizarUrlCloudinary(fotoPath, width: 100);
                                            return Image.network(
                                              urlLiviana, 
                                              fit: BoxFit.cover, 
                                              errorBuilder: (_,__,___) => const Icon(Icons.image, color: Colors.grey, size: 20)
                                            );
                                          }

                                          return const Icon(Icons.image, color: Colors.grey, size: 20);
                                        }(),
                                      ),
                                      title: Text(
                                        p['nombre'], 
                                        style: TextStyle(fontSize: 13, fontWeight: isSel ? FontWeight.bold : FontWeight.w600),
                                        maxLines: 2, overflow: TextOverflow.ellipsis,
                                      ),
                                      subtitle: Text(
                                        "\$${precioVenta.toStringAsFixed(0)}", 
                                        style: TextStyle(fontSize: 11, color: isOscuro ? Colors.greenAccent : Colors.green, fontWeight: FontWeight.bold)
                                      ),
                                      trailing: Checkbox(
                                        activeColor: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1),
                                        checkColor: isOscuro ? Colors.black : Colors.white,
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                        value: isSel,
                                        onChanged: (val) {
                                          setStateDialog(() {
                                            if (val == true) prodsSeleccionados.add(p['id']);
                                            else prodsSeleccionados.remove(p['id']);
                                          });
                                        },
                                      ),
                                    ),
                                  );
                                },
                              ),
                      ),
                    ),
                  ]
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text("CANCELAR")),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0D47A1), foregroundColor: Colors.white),
                onPressed: () async {
                  String n = nombreCtrl.text.trim();
                  if (n.isEmpty) return;
                  final db = await DBHelper.instance.database;
                  
                  if (categoriaAEditar == null) {
                    final allCats = await db.query('categorias', orderBy: 'orden ASC');
                    Batch batchLocal = db.batch();
                    for (int i = 0; i < allCats.length; i++) {
                      batchLocal.update('categorias', {'orden': i + 1}, where: 'id = ?', whereArgs: [allCats[i]['id']]);
                    }
                    await batchLocal.commit(noResult: true);
                    await db.insert('categorias', {'nombre': n, 'activo': 1, 'orden': 0, 'ultima_modificacion': DateTime.now().toIso8601String()});
                    for (int pid in prodsSeleccionados) await db.update('productos', {'categoria': n}, where: 'id = ?', whereArgs: [pid]);
                    if (_esPremium) {
                      await ServicioNube.compilarYSubirCatalogoRTDB();
                    }
                  } else {
                    String nombreAntiguo = categoriaAEditar['nombre'];
                    await db.update('categorias', {'nombre': n, 'ultima_modificacion': DateTime.now().toIso8601String()}, where: 'id = ?', whereArgs: [categoriaAEditar['id']]);
                    await db.rawUpdate('UPDATE productos SET categoria = ? WHERE categoria = ?', [n, nombreAntiguo]);
                    
                    if (_esPremium) {
                      await ServicioNube.compilarYSubirCatalogoRTDB();
                    }
                  }
                  if(mounted) Navigator.pop(ctx);
                  _cargar();
                },
                child: Text(categoriaAEditar == null ? "CREAR" : "GUARDAR")
              )
            ],
          );
        }
      )
    );
  }

  void _confirmarEliminarCategoria(int idCat, String nombreCat) {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(context).cardColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 28),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                "¿Eliminar Categoría?",
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                  color: isOscuro ? Colors.white : Colors.black,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          "¿Estás seguro de que deseas eliminar la categoría \"$nombreCat\"?\n\nLos productos asociados NO se borrarán, pasarán a la sección \"OTROS PRODUCTOS\".",
          style: TextStyle(
            fontSize: 13,
            color: isOscuro ? Colors.white70 : Colors.black87,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("CANCELAR", style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _eliminarCategoria(idCat, nombreCat);
            },
            child: const Text("ELIMINAR", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  // 🔥 MODAL DE SELECCIÓN DE PRODUCTOS A COMPARTIR (Actualizado)
  void _mostrarDialogoCompartirCategoria(String categoriaNombre, List<Map<String, dynamic>> prods) {
    if (prods.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Esta categoría no tiene productos activos.")));
      return;
    }

    List<int> seleccionados = []; // 🔥 Todo deseleccionado por defecto

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateDialog) {
          final isOscuro = Theme.of(context).brightness == Brightness.dark;

          return AlertDialog(
            backgroundColor: Theme.of(context).cardColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text("Compartir de: $categoriaNombre", style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16)),
                const SizedBox(height: 6),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10,
                  children: [
                    const Text("Selecciona para enviar:", style: TextStyle(fontSize: 12, color: Colors.grey)),
                    TextButton.icon(
                      onPressed: () {
                        setStateDialog(() {
                          if (seleccionados.length == prods.length) {
                            seleccionados.clear(); // Deseleccionar todos
                          } else {
                            seleccionados = prods.map((p) => p['id'] as int).toList(); // Seleccionar todos
                          }
                        });
                      },
                      icon: Icon(seleccionados.length == prods.length ? Icons.deselect : Icons.select_all, size: 16),
                      label: Text(seleccionados.length == prods.length ? "Ninguno" : "Todos", style: const TextStyle(fontSize: 12)),
                      style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    )
                  ],
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: MediaQuery.of(context).size.height * 0.45,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: prods.length,
                itemBuilder: (context, idx) {
                  final p = prods[idx];
                  final int pId = p['id'] as int;
                  final isSel = seleccionados.contains(pId);
                  final String fotoPath = p['foto_path']?.toString() ?? "";
                  final double precioVenta = (p['precio_venta'] as num).toDouble();

                  return Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    decoration: BoxDecoration(
                      color: isSel 
                          ? (isOscuro ? Colors.cyanAccent.withOpacity(0.08) : Colors.blue.withOpacity(0.05))
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(15),
                      border: Border.all(
                        color: isSel 
                            ? (isOscuro ? Colors.cyanAccent : Colors.blue) 
                            : (isOscuro ? Colors.white10 : Colors.grey.shade200)
                      )
                    ),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      onTap: () {
                        setStateDialog(() {
                          if (isSel) {
                            seleccionados.remove(pId);
                          } else {
                            seleccionados.add(pId);
                          }
                        });
                      },
                      leading: Container(
                        width: 45, height: 45,
                        decoration: BoxDecoration(
                          color: isOscuro ? Colors.black26 : Colors.grey.shade100,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: () {
                          if (fotoPath.isEmpty) return const Icon(Icons.image, color: Colors.grey, size: 20);
                          String? rutaLegible = _obtenerRutaFisicaLegibleSync(fotoPath);
                          if (rutaLegible != null) {
                            return Image.file(File(rutaLegible), fit: BoxFit.cover, gaplessPlayback: true);
                          }
                          if (fotoPath.startsWith('http')) {
                            String urlLiviana = optimizarUrlCloudinary(fotoPath, width: 100);
                            return Image.network(urlLiviana, fit: BoxFit.cover, errorBuilder: (_,__,___) => const Icon(Icons.image, color: Colors.grey, size: 20));
                          }
                          if (fotoPath.length > 500) {
                            return Image.memory(base64Decode(fotoPath), fit: BoxFit.cover, gaplessPlayback: true);
                          }
                          if (File(fotoPath).existsSync()) {
                            return Image.file(File(fotoPath), fit: BoxFit.cover, gaplessPlayback: true);
                          }
                          
                          return const Icon(Icons.image, color: Colors.grey, size: 20);
                        }(),
                      ),
                      title: Text(
                        p['nombre'], 
                        style: TextStyle(fontSize: 13, fontWeight: isSel ? FontWeight.bold : FontWeight.w600),
                        maxLines: 2, overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        "\$${precioVenta.toStringAsFixed(0)}", 
                        style: TextStyle(fontSize: 11, color: isOscuro ? Colors.greenAccent : Colors.green, fontWeight: FontWeight.bold)
                      ),
                      trailing: Checkbox(
                        activeColor: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1),
                        checkColor: isOscuro ? Colors.black : Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                        value: isSel,
                        onChanged: (val) {
                          setStateDialog(() {
                            if (val == true) seleccionados.add(pId);
                            else seleccionados.remove(pId);
                          });
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
            actionsPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx), 
                child: const Text("CANCELAR", style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold))
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: isOscuro ? Colors.cyanAccent.shade700 : const Color(0xFF0D47A1), 
                  foregroundColor: isOscuro ? Colors.black : Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12)
                ),
                onPressed: seleccionados.isEmpty ? null : () {
                  List<Map<String, dynamic>> prodsCompartir = prods.where((p) => seleccionados.contains(p['id'])).toList();
                  _compartirMultiplesProductos(categoriaNombre, prodsCompartir);
                },
                child: Text(
                  seleccionados.isEmpty ? "COMPARTIR" : "COMPARTIR (${seleccionados.length})", 
                  style: const TextStyle(fontWeight: FontWeight.w900)
                ),
              ),
            ],
          );
        }
      )
    );
  }
  
  Future<Uint8List> _escribirNombreEnImagen(Uint8List bytes, String texto) async {
    final ui.Codec codec = await ui.instantiateImageCodec(bytes, targetWidth: 800);
    final ui.FrameInfo frameInfo = await codec.getNextFrame();
    final ui.Image image = frameInfo.image;

    final ui.PictureRecorder recorder = ui.PictureRecorder();
    final Canvas canvas = Canvas(recorder);
    
    canvas.drawImage(image, Offset.zero, Paint());

    final double altoBarra = image.height * 0.15;
    final rect = Rect.fromLTRB(0, image.height - altoBarra, image.width.toDouble(), image.height.toDouble());
    canvas.drawRect(rect, Paint()..color = Colors.black.withOpacity(0.6));

    final textPainter = TextPainter(
      text: TextSpan(
        text: texto, 
        style: TextStyle(color: Colors.white, fontSize: altoBarra * 0.5, fontWeight: FontWeight.bold)
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    );
    textPainter.layout(maxWidth: image.width.toDouble() - 40);
    textPainter.paint(canvas, Offset(20, image.height - altoBarra + (altoBarra * 0.2)));

    final ui.Image imgConTexto = await recorder.endRecording().toImage(image.width, image.height);
    final ByteData? byteData = await imgConTexto.toByteData(format: ui.ImageByteFormat.png);
    return byteData!.buffer.asUint8List();
  }

  Future<void> _compartirMultiplesProductos(String categoriaNombre, List<Map<String, dynamic>> seleccionados) async {
    if (seleccionados.isEmpty) return;
    
    // 🚀 MUESTRA EL CARTEL "CARGANDO..." DE INMEDIATO
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(color: Color(0xFF0D47A1)),
            SizedBox(width: 20),
            Expanded(child: Text("Preparando catálogo para compartir...")),
          ],
        ),
      ),
    );

    try {
      List<XFile> files = [];
      StringBuffer sb = StringBuffer();
      
      String formatMoney(double val) {
        return '\$${val.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (Match m) => '${m[1]}.')}';
      }

      sb.writeln("📂 *CATEGORÍA: ${categoriaNombre.toUpperCase()}*");
      sb.writeln("━━━━━━━━━━━━━━━━━━━━\n");

      final tempDir = await getTemporaryDirectory();
      final String timestamp = DateTime.now().microsecondsSinceEpoch.toString(); // 🔥 Microsegundos únicos

      final shareFolder = Directory('${tempDir.path}/share_$timestamp');
      if (!await shareFolder.exists()) await shareFolder.create(recursive: true);

      for (var p in seleccionados) {
        String nombre = p['nombre']?.toString() ?? "Producto";
        String descPct = p['descuento']?.toString() ?? "0";
        double descVal = double.tryParse(descPct) ?? 0;
        double pOriginal = (p['precio_venta'] as num?)?.toDouble() ?? 0.0;
        double pFinal = pOriginal - (pOriginal * (descVal / 100));

        final user = FirebaseAuth.instance.currentUser;

        if (descVal > 0) {
          String? vencOferta = formatearVencimientoDescuento(
            p['fecha_fin_descuento'],
            corto: false,
          );
          sb.writeln("• *$nombre* (En Oferta 🔥)");
          sb.writeln(
            " ↳ Precio: *${formatMoney(pFinal)}* ~${formatMoney(pOriginal)}~ (-${descVal.toStringAsFixed(0)}%)",
          );
          if (vencOferta != null) {
            sb.writeln("   ⏳ *Oferta válida $vencOferta*");
          }
        } else {
          sb.writeln("• *$nombre*");
          sb.writeln(" ↳ Precio: *${formatMoney(pFinal)}*");
        }

        // 🔥 LINK DIRECTO PARA CADA PRODUCTO DE LA LISTA
        if (user != null) {
          sb.writeln(
            "   👉 *¡Pedir aquí!:* https://boxi-catalogo.web.app/catalogo/?id=${user.uid}&prod=${p['id']}",
          );
        }
        sb.writeln("");

        String imgData = p['foto_path']?.toString() ?? "";
        if (imgData.isNotEmpty) {
          try {
            Uint8List? bytesImagen;
            
            String? rutaSegura = _obtenerRutaFisicaLegibleSync(imgData);
            if (rutaSegura != null) {
              bytesImagen = await File(rutaSegura).readAsBytes();
            } else if (imgData.startsWith('http')) {
              String urlOptimizada = optimizarUrlCloudinary(imgData, width: 800);
              final response = await http.get(Uri.parse(urlOptimizada)).timeout(const Duration(seconds: 8));
              if (response.statusCode == 200) bytesImagen = response.bodyBytes;
            } else if (imgData.length > 500) {
              bytesImagen = base64Decode(imgData);
            } else {
              File fileLocal = File(imgData);
              if (fileLocal.existsSync()) bytesImagen = await fileLocal.readAsBytes();
            }

            if (bytesImagen != null) {
              Uint8List bytesConTexto = await _escribirNombreEnImagen(bytesImagen, nombre);

              // 🔥 Formato JPG liviano y rápido para múltiples grupos
              final file = File('${shareFolder.path}/cat_share_${p['id']}_$timestamp.jpg');
              await file.writeAsBytes(bytesConTexto, flush: true);
              files.add(XFile(file.path, mimeType: 'image/jpeg'));
            }
          } catch (e) {
            debugPrint("Error procesando imagen de categoría: $e");
          }
        }
      }

      if (mounted) Navigator.pop(context); 
      await Future.delayed(const Duration(milliseconds: 500)); 

      if (files.isNotEmpty) {
        await Share.shareXFiles(files, text: sb.toString());
      } else {
        await Share.share(sb.toString());
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // Quita el cartel si hay error
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Error al empaquetar imágenes")));
      }
    }
  }
  
  void _mostrarAgradecimiento() {
    const correo = "Revisordecuenta@gmail.com";
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(context).cardColor,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(children: [
          const Icon(Icons.favorite, color: Colors.redAccent),
          const SizedBox(width: 8),
          Text("Usuario Premium",
              style:
                  TextStyle(color: isOscuro ? Colors.white : Colors.black))
        ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              "Muchas gracias por tu apoyo querid@ usuario Premium 🙌\n\nSugerencias o problemas:",
              style: TextStyle(
                  color: isOscuro ? Colors.white70 : Colors.black87),
            ),
            const SizedBox(height: 15),
            InkWell(
              onTap: () {
                Clipboard.setData(const ClipboardData(text: correo));
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text("Correo copiado 📋")));
              },
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: isOscuro
                        ? Colors.white.withOpacity(0.05)
                        : Colors.grey.shade200,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                        color: isOscuro
                            ? Colors.white10
                            : Colors.transparent)),
                child: Row(children: [
                  Icon(Icons.email,
                      size: 18,
                      color:
                          isOscuro ? Colors.cyanAccent : Colors.black54),
                  const SizedBox(width: 8),
                  Expanded(
                      child: Text(correo,
                          style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 11,
                              color:
                                  isOscuro ? Colors.white : Colors.black))),
                  Icon(Icons.copy,
                      size: 16,
                      color: isOscuro ? Colors.white38 : Colors.grey)
                ]),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text("CERRAR",
                  style: TextStyle(
                      color: isOscuro
                          ? Colors.cyanAccent
                          : const Color(0xFF0D47A1),
                      fontWeight: FontWeight.bold)))
        ],
      ),
    );
  }

  void _mostrarDetalleProducto(Map<String, dynamic> p_parcial) async {
    final db = await DBHelper.instance.database;
    final res = await db.query(
      'productos',
      where: 'id = ?',
      whereArgs: [p_parcial['id']],
    );
    if (res.isEmpty || !mounted) return;
    final p = res.first; // Tenemos el producto completo

    double precioOriginal = (p['precio_venta'] as num?)?.toDouble() ?? 0.0;
    double costo = (p['precio_compra'] as num?)?.toDouble() ?? 0.0;

    // 🔥 Usamos el escudo para verificar si el descuento ya venció
    double descPct = obtenerDescuentoVigente(
      p['descuento'],
      p['fecha_fin_descuento'],
    );

    double precioFinal = precioOriginal - (precioOriginal * (descPct / 100));
    bool generaPerdida = descPct > 0 && precioFinal < costo;
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;

    String fotoPath = p['foto_path']?.toString() ?? "";
    String nombreProd = p['nombre']?.toString() ?? "Producto sin nombre";
    String descProd = p['descripcion']?.toString() ?? "";

    String? hastaFecha = formatearVencimientoDescuento(
      p['fecha_fin_descuento'],
      corto: false,
    );
    String textoOfertaModal = hastaFecha != null
        ? "OFERTA -${_formatDesc(descPct)}% $hastaFecha"
        : "OFERTA -${_formatDesc(descPct)}%";

    // RESOLUCIÓN DE IMAGEN
    dynamic imagenAProcesar;
    if (fotoPath.isNotEmpty) {
      String? rutaSegura = await ServicioNube.obtenerRutaLegibleSegura(
        fotoPath,
      );
      if (rutaSegura != null) {
        imagenAProcesar = File(rutaSegura);
      } else {
        if (fotoPath.startsWith('http')) {
          imagenAProcesar = fotoPath;
          final appDir = await getApplicationDocumentsDirectory();
          ServicioNube.descargarFotoIndividualEnSegundoPlano(
            fotoPath,
            '${appDir.path}/Boxi',
          );
        } else {
          imagenAProcesar = null;
        }
      }
    }

    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Theme.of(context).cardColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Stack(
                children: [
                  imagenAProcesar != null
                      ? GestureDetector(
                          onTap: () => _ampliarImagen(
                            context,
                            imagenAProcesar is File
                                ? imagenAProcesar.path
                                : imagenAProcesar,
                            nombreProd,
                          ),
                          child: Container(
                            color: Colors.black,
                            width: double.infinity,
                            height: 280,
                            child: imagenAProcesar is File
                                ? Image.file(
                                    imagenAProcesar,
                                    fit: BoxFit.contain,
                                  )
                                : Image.network(
                                    imagenAProcesar.toString(),
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, __, ___) => const Icon(
                                      Icons.broken_image,
                                      color: Colors.white,
                                      size: 60,
                                    ),
                                  ),
                          ),
                        )
                      : Container(
                          height: 250,
                          width: double.infinity,
                          color: isOscuro
                              ? Colors.white10
                              : Colors.grey.shade200,
                          child: const Icon(
                            Icons.image,
                            size: 60,
                            color: Colors.grey,
                          ),
                        ),
                  if (descPct > 0)
                    Positioned(
                      top: 15,
                      left: 15,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.red,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          textoOfertaModal,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ),

                  // 🔥 AVISO FLOTANTE SOBRE LA IMAGEN EN EL OJITO
                  if (imagenAProcesar != null)
                    Positioned(
                      bottom: 12,
                      right: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withOpacity(0.65),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.white24),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.zoom_in,
                              color: Colors.cyanAccent,
                              size: 14,
                            ),
                            SizedBox(width: 4),
                            Text(
                              "Toca para hacer zoom",
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: GestureDetector(
                            onTap: () {
                              Clipboard.setData(
                                ClipboardData(text: nombreProd),
                              );
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    "Nombre del producto copiado 📋",
                                  ),
                                  duration: Duration(seconds: 1),
                                ),
                              );
                            },
                            child: Tooltip(
                              message: "Toca para copiar",
                              child: Text(
                                nombreProd,
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w900,
                                  color: isOscuro ? Colors.white : Colors.black,
                                ),
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          icon: Icon(
                            Icons.share,
                            size: 28,
                            color: isOscuro
                                ? Colors.cyanAccent
                                : const Color(0xFF0D47A1),
                          ),
                          onPressed: () => _compartirProducto(p),
                        ),
                      ],
                    ),
                    const SizedBox(height: 15),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (descPct > 0) ...[
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                "Precio Original",
                                style: TextStyle(
                                  fontSize: 11,
                                  color: isOscuro
                                      ? Colors.white54
                                      : Colors.grey,
                                ),
                              ),
                              Text(
                                "\$${precioOriginal.toStringAsFixed(0)}",
                                style: const TextStyle(
                                  fontSize: 16,
                                  color: Colors.red,
                                  decoration: TextDecoration.lineThrough,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 20),
                        ],
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              descPct > 0
                                  ? "Precio con Descuento"
                                  : "Precio de Venta",
                              style: TextStyle(
                                fontSize: 11,
                                color: isOscuro ? Colors.white54 : Colors.grey,
                              ),
                            ),
                            Text(
                              "\$${precioFinal.toStringAsFixed(0)}",
                              style: TextStyle(
                                fontSize: 28,
                                color: descPct > 0
                                    ? (isOscuro
                                          ? Colors.greenAccent
                                          : Colors.green)
                                    : (isOscuro
                                          ? Colors.cyanAccent
                                          : const Color(0xFF0D47A1)),
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    if (generaPerdida)
                      Container(
                        margin: const EdgeInsets.only(top: 15),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.red.withOpacity(0.1),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: Colors.red.withOpacity(0.3),
                          ),
                        ),
                        child: const Row(
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              color: Colors.redAccent,
                              size: 20,
                            ),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                "Este descuento genera pérdidas.",
                                style: TextStyle(
                                  color: Colors.redAccent,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 25),
                    Text(
                      "Descripción (Toca para copiar):",
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: isOscuro
                            ? Colors.blue.shade200
                            : Colors.blueGrey,
                      ),
                    ),
                    const SizedBox(height: 8),
                    GestureDetector(
                      onTap: () {
                        if (descProd.trim().isNotEmpty) {
                          Clipboard.setData(ClipboardData(text: descProd));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text("Descripción copiada 📋"),
                              duration: Duration(seconds: 1),
                            ),
                          );
                        }
                      },
                      child: Tooltip(
                        message: "Toca para copiar",
                        child: Text(
                          descProd.trim().isNotEmpty
                              ? descProd
                              : "No hay descripción disponible.",
                          style: TextStyle(
                            fontSize: 15,
                            color: isOscuro ? Colors.white70 : Colors.black87,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: isOscuro
                        ? Colors.white12
                        : const Color(0xFF0D47A1),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(15),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 15),
                  ),
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(
                    "CERRAR",
                    style: TextStyle(
                      color: isOscuro ? Colors.white70 : Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _compartirProducto(Map<String, dynamic> p) async {
    try {
      String nombre = p['nombre']?.toString() ?? "Producto";
      String descripcion = p['descripcion']?.toString() ?? "";
      String imgData = p['foto_path']?.toString() ?? "";
      
      String text = "*$nombre*\n";
      if (descripcion.trim().isNotEmpty) {
        text += "\n📝 $descripcion\n";
      }
      
      double precioOriginal = (p['precio_venta'] as num?)?.toDouble() ?? 0.0;

      // 🔥 Validación estricta: Si el descuento ya venció, se descarta y toma 0.0
      double descPct = obtenerDescuentoVigente(
        p['descuento'],
        p['fecha_fin_descuento'],
      );

      double precioFinal = precioOriginal - (precioOriginal * (descPct / 100));

      if (precioOriginal > 0) {
        if (descPct > 0) {
          String? vencOferta = formatearVencimientoDescuento(
            p['fecha_fin_descuento'],
            corto: false,
          );
          text += "\n❌ Antes: ~\$${precioOriginal.toStringAsFixed(0)}~";
          text +=
              "\n🔥 *AHORA: \$${precioFinal.toStringAsFixed(0)}* (-${_formatDesc(descPct)}%)";
          if (vencOferta != null) {
            text += "\n⏳ *Oferta válida $vencOferta*";
          }
        } else {
          text += "\n💰 *Precio: \$${precioFinal.toStringAsFixed(0)}*";
        }
      }
      // 🔥 Si el precio es 0 o menor, no agregamos absolutamente nada de texto ni saltos de línea aquí.

      // 🔥 LINK DIRECTO CON COMPRA EN 1-CLIC (Sin espacios dobles)
      final user = FirebaseAuth.instance.currentUser;
      if (user != null) {
        text = text.trim(); // 👈 Elimina cualquier salto de línea sobrante
        text +=
            "\n\n🛍️ *¡LO QUIERO! Pídelo aquí:*\nhttps://boxi-catalogo.web.app/catalogo/?id=${user.uid}&prod=${p['id']}";
      }
      final List<Map<String, dynamic>> fotosDb = [];
      String varStr = p['variantes']?.toString() ?? "";
      if (varStr.length > 5) {
        try {
          List<dynamic> dec = jsonDecode(varStr);
          var grupos = (dec.isNotEmpty && !dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
          for (var g in grupos) {
            for (var o in g['opciones']) {
              bool esActiva = o['activo'] != false;
              if (esActiva && o['foto_path'] != null && o['foto_path'].toString().isNotEmpty) {
                fotosDb.add({
                  'variante_nombre': o['nombre'],
                  'foto_base64': o['foto_path']
                });
              }
            }
          }
        } catch (_) {}
      }

      // 2. FILTRAMOS DUPLICADOS
      final Set<String> seenPhotos = {};
      final List<Map<String, dynamic>> fotosFiltradas = [];
      for (var f in fotosDb) {
        final String base64Str = f['foto_base64'] as String? ?? '';
        if (base64Str.isNotEmpty && !seenPhotos.contains(base64Str)) {
          seenPhotos.add(base64Str);
          fotosFiltradas.add(f);
        }
      }

      List<String> fotosSeleccionadasRutas = [];
      bool procederACompartir = true;
      bool? compartirSeleccion;

      // 3. MOSTRAMOS EL DIÁLOGO AL INSTANTE (Sin retrasos)
      if (fotosFiltradas.isNotEmpty && mounted) {
        final Map<int, bool> seleccionadas = {};
        for (int i = 0; i < fotosFiltradas.length; i++) {
          seleccionadas[i] = true; // Todo seleccionado por defecto
        }

        compartirSeleccion = await showDialog<bool?>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => StatefulBuilder(
            builder: (context, setSt) {
              final isOscuro = Theme.of(context).brightness == Brightness.dark;
              return AlertDialog(
                backgroundColor: Theme.of(context).cardColor,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                title: const Text("Compartir fotos de variantes", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                content: SizedBox(
                  width: double.maxFinite,
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: fotosFiltradas.length,
                    itemBuilder: (c, idx) {
                      final f = fotosFiltradas[idx];
                      final String nombreVar = f['variante_nombre']?.toString() ?? 'Variante';
                      final String rutaFoto = f['foto_base64']?.toString() ?? '';

                      return CheckboxListTile(
                        activeColor: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1),
                        secondary: Container(
                          width: 40, height: 40,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(color: Colors.grey.shade300),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: () {
                            // 🔥 CARGA ASÍNCRONA: No bloquea la pantalla, prioridad 100% LOCAL
                            if (rutaFoto.isEmpty) return const Icon(Icons.image, color: Colors.grey, size: 20);

                            String? rutaLegible = _obtenerRutaFisicaLegibleSync(rutaFoto);
                            if (rutaLegible != null) {
                              return Image.file(File(rutaLegible), fit: BoxFit.cover, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, size:20));
                            }
                            if (rutaFoto.startsWith('http')) {
                              // Usa miniatura web súper liviana solo para la vista previa
                              String urlLiviana = optimizarUrlCloudinary(rutaFoto, width: 100);
                              return Image.network(urlLiviana, fit: BoxFit.cover, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, size:20));
                            }
                            if (rutaFoto.length > 500) {
                              return Image.memory(base64Decode(rutaFoto), fit: BoxFit.cover, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, size:20));
                            }
                            return const Icon(Icons.broken_image, size: 20);
                          }()
                        ),
                        title: Text(nombreVar, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                        value: seleccionadas[idx] ?? false,
                        onChanged: (val) {
                          setSt(() => seleccionadas[idx] = val ?? false);
                        },
                      );
                    },
                  ),
                ),
                actions: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: isOscuro ? Colors.cyanAccent.shade700 : const Color(0xFF0D47A1),
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed: () => Navigator.pop(ctx, true), // Compartir selección
                        child: Text("COMPARTIR CON VARIANTES", style: TextStyle(color: isOscuro ? Colors.black : Colors.white, fontWeight: FontWeight.bold)),
                      ),
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false), // Sólo foto principal
                        child: const Text("SÓLO FOTO PRINCIPAL", style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, null), // Cancelar
                        child: const Text("CANCELAR", style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold)),
                      ),
                    ],
                  )
                ],
              );
            },
          ),
        );

        if (compartirSeleccion == null) {
          procederACompartir = false;
        } else if (compartirSeleccion == true) {
          seleccionadas.forEach((idx, seleccionado) {
            if (seleccionado) {
              fotosSeleccionadasRutas.add(fotosFiltradas[idx]['foto_base64'] as String);
            }
          });
        }
      }

      if (!procederACompartir) return; 

      // ==========================================
      // 🚀 INICIA EL CARTEL "CARGANDO..." MIENTRAS COMPRIME
      // ==========================================
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => const AlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(color: Color(0xFF0D47A1)),
              SizedBox(width: 20),
              Expanded(child: Text("Preparando imágenes, por favor espera...")),
            ],
          ),
        ),
      );

      List<XFile> files = [];
      final tempDir = await getTemporaryDirectory(); 
      final String timestamp = DateTime.now().microsecondsSinceEpoch.toString(); // 🔥 Microsegundos únicos
      
      final shareFolder = Directory('${tempDir.path}/share_$timestamp');
      if (!await shareFolder.exists()) await shareFolder.create(recursive: true);
      
      Future<void> prepararImagenParaWhatsApp(String ruta, String filename) async {
        if (ruta.isEmpty) return;
        try {
          Uint8List? bytesCrudos;
          
          String? rutaSegura = _obtenerRutaFisicaLegibleSync(ruta);
          if (rutaSegura != null) {
            bytesCrudos = await File(rutaSegura).readAsBytes();
          } else if (ruta.startsWith('http')) {
            String urlOpt = optimizarUrlCloudinary(ruta, width: 800);
            final res = await http.get(Uri.parse(urlOpt)).timeout(const Duration(seconds: 8));
            if (res.statusCode == 200) bytesCrudos = res.bodyBytes;
          } else if (ruta.length > 500) {
            bytesCrudos = base64Decode(ruta);
          } else {
            File f = File(ruta);
            if (f.existsSync()) bytesCrudos = await f.readAsBytes();
          }

          if (bytesCrudos != null) {
            final codec = await ui.instantiateImageCodec(bytesCrudos, targetWidth: 800);
            final frame = await codec.getNextFrame();
            final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);

            // 🔥 Formato JPG super liviano e identificador nativo para WhatsApp
            final file = File('${shareFolder.path}/$filename.jpg');
            await file.writeAsBytes(data!.buffer.asUint8List(), flush: true);
            files.add(XFile(file.path, mimeType: 'image/jpeg'));
          }
        } catch (e) {
          debugPrint("Error procesando imagen para compartir: $e");
        }
      }

      if (compartirSeleccion == false || compartirSeleccion == null) {
        await prepararImagenParaWhatsApp(imgData, 'prod_share_${p['id']}_$timestamp');
      } else {
        for (int i = 0; i < fotosSeleccionadasRutas.length; i++) {
          await prepararImagenParaWhatsApp(fotosSeleccionadasRutas[i], 'var_share_${p['id']}_${i}_$timestamp');
        }
      }
      
      if (mounted) Navigator.pop(context); 
      await Future.delayed(const Duration(milliseconds: 500)); // 🔥 Pausa de 500ms para asegurar el envío masivo

      if (files.isNotEmpty) {
        await Share.shareXFiles(files, text: text);
      } else {
        await Share.share(text);
      }
    } catch (e) {
      if (mounted) Navigator.pop(context); // Cierra el cartel si hay error
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Error al compartir el producto")));
    }
  }

  @override
  Widget build(BuildContext context) {
    bool esHorizontal = MediaQuery.of(context).orientation == Orientation.landscape;
    double total = carrito.fold(0, (sum, i) => sum + (i['precio_venta'] * i['cantidad']));
    List<int> listaActual = esHorizontal ? _colsHorizontal : _colsVertical;
    int columnasActuales = listaActual[_columnasIndex % listaActual.length];
    User? user = FirebaseAuth.instance.currentUser;
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (await _confirmarRegresoBienvenida() && mounted) {
          Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const PantallaBienvenida()));
        }
      },
      child: Stack( // 🔥 Envolvemos el Scaffold en un Stack para poder superponer el modal
        children: [
          Scaffold(
            resizeToAvoidBottomInset: false, // 🔥 CIERRE DEL TECLADO INSTANTÁNEO
            appBar: AppBar(backgroundColor: isOscuro ? const Color(0xFF0D1B2A) : const Color(0xFF0D47A1),
              titleSpacing: 0,
              leading: widget.esAdmin ? null : IconButton(
                icon: const Icon(Icons.arrow_back), 
                onPressed: () async {
                  if (await _confirmarRegresoBienvenida()) {
                    if(mounted) Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const PantallaBienvenida()));
                  }
                }
              ),
              title: _estaBuscando 
                ? Padding(
                    padding: const EdgeInsets.only(left: 15),
                    child: TextField(
                      controller: _searchCtrl, 
                      autofocus: true, 
                      decoration: const InputDecoration(hintText: 'Buscar...', border: InputBorder.none, hintStyle: TextStyle(color: Colors.white70)), 
                      style: const TextStyle(color: Colors.white), 
                      onChanged: (v) => _aplicarFiltro()
                    ),
                  )
                : Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children:[
                        const Icon(Icons.home_rounded, color: Colors.white, size: 22),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            widget.esAdmin ? 'Inicio' : 'Ventas', 
                            style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
              actions: [
                if (widget.esAdmin)
                  IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 35),
                    icon: Icon(Icons.share, size: 22, color: _esPremium ? Colors.greenAccent : Colors.white70),
                    tooltip: "Compartir Catálogo Web",
                    onPressed: _compartirCatalogo,
                  ),
                IconButton(
                  icon: Icon(_estaBuscando ? Icons.close : Icons.search), 
                  onPressed: () => setState(() { 
                    _estaBuscando = !_estaBuscando; // Al darle close, esto pasa a false
                    if (!_estaBuscando) {
                      _searchCtrl.clear();
                      _aplicarFiltro();
                    }
                  })
                ),
                if (_esPremium) 
                  InkWell(
                    onTap: _mostrarAgradecimiento,
                    child: Container(
                      margin: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      decoration: BoxDecoration(border: Border.all(color: Colors.amberAccent), borderRadius: BorderRadius.circular(8), color: Colors.amber.withOpacity(0.2)),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children:[
                          Icon(Icons.stars, color: Colors.amberAccent, size: 14), 
                          SizedBox(width: 4), 
                          Text("PREMIUM", style: TextStyle(color: Colors.amberAccent, fontWeight: FontWeight.bold, fontSize: 10))
                        ]
                      ),
                    ),
                  )
                else 
                  IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 35),
                    icon: const Icon(Icons.stars, color: Colors.white70, size: 22), 
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PantallaPremium()))
                  ),
                IconButton(
                  padding: const EdgeInsets.only(right: 8, left: 4),
                  constraints: const BoxConstraints(minWidth: 35),
                  icon: Icon(columnasActuales == 1 ? Icons.view_stream : Icons.grid_view_rounded, size: 22), 
                  onPressed: () => setState(() => _columnasIndex = (_columnasIndex + 1) % 4)
                ),
              ],
            ),
            drawer: widget.esAdmin ? _buildDrawer(user) : null,
            
            body: SafeArea(
              child: () {
                bool mostrarPanelCarrito = carrito.isNotEmpty || (widget.esAdmin && _cantidadSolicitudes > 0);

                return esHorizontal 
                  ? Row(
                      children: [
                        Expanded(flex: 7, child: _construirVistaProductos(columnasActuales, esHorizontal)),
                        
                        if (mostrarPanelCarrito) ...[
                          Container(width: 1, color: Colors.grey[300]),
                          Expanded(
                            flex: 3, 
                            child: Column(
                              children: [
                                Expanded(child: _buildCarritoUI(total, esHorizontal)),
                                _buildPieCarrito(),
                              ],
                            )
                          ),
                        ],
                      ]
                    )
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        double alturaPie = 180.0;
                        double alturaBarra = 20.0;
                        double espacioDisponible = constraints.maxHeight;
                        double alturaRenderCarrito = _alturaCarrito;
                        
                        if (espacioDisponible < (_alturaCarrito + alturaPie + 50)) {
                          alturaRenderCarrito = (espacioDisponible - alturaPie - alturaBarra - 20).clamp(0, _alturaCarrito);
                        }

                        // 🔥 ESTRUCTURA UNIFICADA: La lista de productos mantiene siempre el mismo nodo
                        // en la jerarquía, preservando el scroll exacto al aparecer o desaparecer el carrito.
                        return Column(
                          children: [
                            Expanded(
                              child: Container(
                                color: Theme.of(context).scaffoldBackgroundColor,
                                child: _construirVistaProductos(columnasActuales, esHorizontal),
                              ),
                            ),
                            if (mostrarPanelCarrito) ...[
                              if (espacioDisponible > 300)
                                GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onVerticalDragStart: (_) {
                                    setState(() {
                                      _isDraggingCarrito = true;
                                    });
                                  },
                                  onVerticalDragUpdate: (details) {
                                    setState(() {
                                      double maxAllowedH = constraints.maxHeight - 220.0;
                                      double nuevaAltura = _alturaCarrito - details.delta.dy;
                                      if (nuevaAltura < _minAltura) {
                                        nuevaAltura = _minAltura;
                                      } else if (nuevaAltura > maxAllowedH) {
                                        nuevaAltura = maxAllowedH;
                                      }
                                      _alturaCarrito = nuevaAltura;
                                    });
                                  },
                                  onVerticalDragEnd: (details) {
                                    double maxAllowedH = constraints.maxHeight - 220.0;
                                    setState(() {
                                      _isDraggingCarrito = false;
                                      if (_alturaCarrito < 40) _alturaCarrito = _minAltura;
                                      if (_alturaCarrito > maxAllowedH - 40) _alturaCarrito = maxAllowedH;
                                    });
                                  },
                                  child: Container(
                                    width: double.infinity,
                                    height: 20,
                                    color: isOscuro ? Colors.white10 : const Color.fromARGB(54, 2, 159, 238),
                                    child: Center(
                                      child: Container(
                                        width: 50,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: isOscuro ? Colors.white24 : const Color.fromARGB(59, 12, 2, 32),
                                          borderRadius: BorderRadius.circular(10)
                                        )
                                      ),
                                    ),
                                  ),
                                ),
                              AnimatedContainer(
                                duration: _isDraggingCarrito ? Duration.zero : const Duration(milliseconds: 200),
                                curve: Curves.easeOut,
                                height: alturaRenderCarrito,
                                child: _buildCarritoUI(total, esHorizontal)
                              ),
                              _buildPieCarrito(),
                            ],
                          ],
                        );
                      }
                    );
              }(),
            ),
          ),
          if (_mostrarModalNombre) _buildModalNombre(),
        ],
      ),
    );
  }

  Widget _tile(IconData i, String t, Widget s, {int badgeCount = 0, Color badgeColor = Colors.red}) {
    return ListTile(
      leading: Icon(i, color: const Color(0xFF0D47A1)), 
      title: Text(t, style: const TextStyle(fontSize: 13)), 
      trailing: badgeCount > 0 
        ? Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(color: badgeColor, shape: BoxShape.circle),
            child: Text('$badgeCount', style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
          )
        : null,
      onTap: () { Navigator.pop(context); Navigator.push(context, MaterialPageRoute(builder: (_) => s)).then((_) => _cargar()); }
    );
  }

  Widget _buildDrawer(User? user) {
    return Drawer(
      child: Column(
        children: [
          Container(
            color: const Color(0xFF041E42),
            child: SafeArea(
              bottom: false,
              child: Container( // 🔥 Quitamos el InkWell de aquí
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 15),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center, 
                  children:[
                    // 🔥 InkWell SOLO en la bolita del logo
                    InkWell(
                      onTap: _cambiarLogo,
                      borderRadius: BorderRadius.circular(50),
                      child: AnimatedBuilder(
                        animation: ModalRoute.of(context) != null ? const AlwaysStoppedAnimation(0) : const AlwaysStoppedAnimation(0),
                        builder: (context, child) => child!,
                        child: _LogoAnimado(logoProv: _logoImageCached), // 🔥 Usamos el caché de memoria para evitar parpadeo
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text("Toca la imagen para cambiarla", textAlign: TextAlign.center, style: TextStyle(color: Colors.white38, fontSize: 9)),
                    const SizedBox(height: 10),
                    
                    // 🔥 InkWell para editar el nombre del negocio
                    InkWell(
                      onTap: _abrirModalEditar,
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.all(4.0),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  _nombreNegocio.toUpperCase(), 
                                  textAlign: TextAlign.center, 
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16)
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            const Icon(Icons.edit, color: Colors.white54, size: 14), // Lapicito
                          ],
                        ),
                      ),
                    ),

                    if (user != null) ...[
                      const SizedBox(height: 4),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          user.email ?? "", 
                          textAlign: TextAlign.center, 
                          style: TextStyle(
                            color: _esPremium ? Colors.amberAccent : Colors.white54, 
                            fontWeight: _esPremium ? FontWeight.bold : FontWeight.normal,
                            fontSize: 11
                          )
                        ),
                      ),
                    ],
                  ]
                ),
              ),
            ),
          ),
          
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero, 
              children:[
                _tile(
                  Icons.inventory,
                  'Inventario',
                  const PantallaInventario(),
                  badgeCount: _badgeInventario,
                  badgeColor: Colors.red,
                ),
                _tile(Icons.people, 'Vendedores', const PantallaVendedores()),
                _tile(Icons.local_shipping_rounded, 'Proveedores', const PantallaProveedores()),
                _tile(Icons.person_search, 'Clientes', const PantallaClientes(),),
                _tile(Icons.card_giftcard_rounded, 'Tarjetas de Regalo', const PantallaFidelidad(), badgeCount: _badgeFidelidad, badgeColor: Colors.amber.shade800,), // 👈 Insignia activa
                _tile(Icons.receipt_long,'Gestión Pedidos', const PantallaGestionPedidos(), badgeCount: _badgePedidos, badgeColor: Colors.blue,),
                _tile(Icons.bar_chart, 'Finanzas y Estadisticas', const PantallaPresupuestos()),             
                ValueListenableBuilder<ThemeMode>(
                  valueListenable: ServicioTema.modoTema,
                  builder: (context, modo, _) {
                    bool oscuro = modo == ThemeMode.dark;
                    return Container(
                      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                      decoration: BoxDecoration(
                        color: oscuro 
                            ? Colors.white.withOpacity(0.08) 
                            : Colors.white.withOpacity(0.06),
                        borderRadius: BorderRadius.circular(15),
                        border: Border.all(color: Colors.white.withOpacity(0.08)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                        Icon(
                          oscuro ? Icons.dark_mode : Icons.light_mode,
                          color: oscuro ? Colors.amber : Colors.blueGrey,
                          size: 18,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            oscuro ? "Modo Oscuro" : "Modo Claro",
                            style: TextStyle(
                              color: oscuro ? Colors.white : Colors.black87,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        Switch(
                          value: oscuro,
                          onChanged: (v) => ServicioTema.alternar(v),
                          activeColor: Colors.amber,
                          inactiveTrackColor: Colors.grey.shade300,
                        ),
                        ],
                      ),
                    );
                  },
                ),
                const Divider(),
                ListTile(
                  leading: Icon(Icons.share, color: _esPremium ? Colors.green : Colors.orange), 
                  title: Row(
                    children:[
                      const Text("Mi Catálogo Web", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      if (!_esPremium) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(color: Colors.orange.withOpacity(0.2), borderRadius: BorderRadius.circular(5)),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children:[
                              Icon(Icons.lock_outline, size: 10, color: Colors.orange),
                              SizedBox(width: 2),
                              Text("PRO", style: TextStyle(color: Colors.orange, fontSize: 9, fontWeight: FontWeight.bold)),
                            ],
                          ),
                        )
                      ]
                    ],
                  ),
                  onTap: () { Navigator.pop(context); _compartirCatalogo(); }
                ),
                ListTile(leading: const Icon(Icons.backup, color: Colors.teal), title: const Text("Crear copia de seguridad", style: TextStyle(fontSize: 13)), onTap: () { Navigator.pop(context); ServicioRespaldo.exportarBaseDeDatos(context); }),
                ListTile(leading: const Icon(Icons.restore, color: Colors.orange), title: const Text("Cargar copia de seguridad", style: TextStyle(fontSize: 13)), onTap: () { Navigator.pop(context); ServicioRespaldo.importarBaseDeDatos(context, _cargar); }),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.home_work_rounded, color: Color(0xFF0D47A1)), 
                  title: const Text('Volver al Inicio', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)), 
                  onTap: () async { 
                    if (await _confirmarRegresoBienvenida()) {
                      if(mounted) Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const PantallaBienvenida())); 
                    }
                  }
                ),
                ListTile(leading: const Icon(Icons.power_settings_new, color: Colors.red), title: const Text("Cerrar Sesión", style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold, fontSize: 13)), onTap: _gestionarCierreSesion),
                const SizedBox(height: 10),
              ]
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCarritoUI(double total, bool esHorizontal) {
    List<Map<String, dynamic>> carritoOrdenado = List.from(carrito);
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark; // Variable detectada
    carritoOrdenado.sort((a, b) {
      if (a['es_domicilio'] == true) return 1;
      if (b['es_domicilio'] == true) return -1;
      return 0;
    });
    return Container(
      color: Theme.of(context).scaffoldBackgroundColor, 
      child: Column(children:[
        
        // 🔥 ANTI-CRASH: Solo se pinta si hay suficiente espacio vertical para evitar el RenderFlex Error
        if (_alturaCarrito > 45 || esHorizontal)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            color: isOscuro ? Colors.white.withOpacity(0.05) : Colors.blue.shade50.withOpacity(0.1),
            child: Row(children:[
              Icon(
                Icons.shopping_cart_outlined, 
                size: 18, 
                color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1)
              ),
              const SizedBox(width: 6),
              Text(
                'CARRITO', 
                style: TextStyle(
                  fontWeight: FontWeight.bold, 
                  color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1)
                )
              ),
              const Spacer(),
              if (widget.esAdmin && _cantidadSolicitudes > 0)
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.orangeAccent, 
                    foregroundColor: Colors.white, 
                    minimumSize: const Size(0, 30), 
                    shape: const StadiumBorder()
                  ),
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PantallaSolicitudes())),
                  icon: const Icon(Icons.inbox, size: 14),
                  label: Text("$_cantidadSolicitudes WEB", style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
                ),
            ]),
          ),
          
        Expanded(
          child: ClipRect(
            child: carrito.isEmpty 
            ? const Center(
              child: FittedBox( // ← evita overflow cuando la altura es ~0
                child: Text('Vacío', style: TextStyle(color: Colors.grey)),
              ),
            ) 
            
            : ListView.separated(
              padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
              itemCount: carritoOrdenado.length,
              separatorBuilder: (c, i) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final item = carritoOrdenado[i];
                String idCartKey = item['cart_id'].toString();
                double precioBase = (item['precio_venta'] as num).toDouble();
                bool esDom = item['es_domicilio'] == true;
                double desc = esDom ? 0 : (_aplicarDescuentoGlobal ? _descuentoGlobalPct : (item['descuento'] ?? 0).toDouble());
                double precioFinal = precioBase - (precioBase * (desc / 100));
                final Color colorPrecioCarrito = isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1);
                Widget campoEdicionManual() => SizedBox(
                  width: 45,
                  child: TextFormField(
                    key: ValueKey("edit_${idCartKey}_${item['cantidad']}"),
                    initialValue: "${item['cantidad']}",
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontWeight: FontWeight.w900, 
                      fontSize: 15, 
                      color: isOscuro ? Colors.white : Colors.black
                    ),
                    decoration: const InputDecoration(border: InputBorder.none, isDense: true, contentPadding: EdgeInsets.zero),
                    onFieldSubmitted: (v) {
                      int? nueva = int.tryParse(v);
                      if (nueva != null && nueva >= 1) {
                        int diferencia = nueva - (item['cantidad'] as int);
                        _actualizarCarrito(item, diferencia, cartId: idCartKey);
                      }
                    },
                  ),
                );
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: esHorizontal 
                  ? Column( // --- VISTA HORIZONTAL ---
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(item['nombre'], style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: isOscuro ? Colors.white : Colors.black), maxLines: 2),
                        Text(
                          desc > 0 
                            ? "(-${_formatDesc(desc)}%) \$${precioFinal.toStringAsFixed(0)}" 
                            : "\$${precioBase.toStringAsFixed(0)}", 
                          style: TextStyle(color: colorPrecioCarrito, fontSize: 11, fontWeight: FontWeight.bold) // ✅ CORREGIDO
                        ),
                        const SizedBox(height: 5),
                        if (!esDom)
                          Row(children: [
                            _btnCant(Icons.remove_circle, Colors.red, () => _actualizarCarrito(item, -1, cartId: idCartKey)),
                            campoEdicionManual(),
                            _btnCant(Icons.add_circle, Colors.green, () => _actualizarCarrito(item, 1, cartId: idCartKey)),
                            const Spacer(),
                            IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: Colors.grey), onPressed: () => setState(() => carrito.removeWhere((x) => x['cart_id'] == idCartKey))),
                          ])
                        else
                          Align(alignment: Alignment.centerRight, child: IconButton(icon: const Icon(Icons.delete_outline, color: Colors.red), onPressed: () => setState(() => carrito.removeWhere((x) => x['es_domicilio'] == true)))),
                      ],
                    )
                  : Row( // --- VISTA VERTICAL ---
                      children:[
                        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children:[
                          Text(item['nombre'], style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: isOscuro ? Colors.white : Colors.black)),
                          Text(
                            desc > 0 
                              ? "(-${_formatDesc(desc)}%) \$${precioFinal.toStringAsFixed(0)}" 
                              : "\$${precioBase.toStringAsFixed(0)}", 
                            style: TextStyle(color: colorPrecioCarrito, fontSize: 11, fontWeight: FontWeight.bold)
                          ),
                        ])),
                        if (esDom)
                          IconButton(icon: const Icon(Icons.delete_outline, color: Colors.red), onPressed: () => setState(() => carrito.removeWhere((x) => x['es_domicilio'] == true)))
                        else
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            _btnCant(Icons.remove_circle, Colors.red, () => _actualizarCarrito(item, -1, cartId: idCartKey)),
                            campoEdicionManual(),
                            _btnCant(Icons.add_circle, Colors.green, () => _actualizarCarrito(item, 1, cartId: idCartKey)),
                            const SizedBox(width: 5),
                            _btnCant(Icons.delete_outline, Colors.grey, () => setState(() => carrito.removeWhere((x) => x['cart_id'] == idCartKey))),
                          ])
                      ],
                    ),
                );
              },
            ),
        ),
        ),
      ]),
    );
  }
  String _formatDesc(double pct) {
    if (pct <= 0) return "0";
    if (pct == pct.roundToDouble()) return pct.toInt().toString();
    String formateado = pct.toStringAsFixed(1);
    return formateado.endsWith('.0') ? pct.toInt().toString() : formateado;
  }
  Widget _btnCant(IconData icon, Color color, VoidCallback onTap) => 
    IconButton(icon: Icon(icon, size: 22, color: color), onPressed: onTap, constraints: const BoxConstraints(), padding: const EdgeInsets.all(4));

  Widget _buildPieCarrito() {
    // 1. Primero calculamos el subtotal bruto del carrito sin descuento global
    double subtotalBruto = carrito.fold(0, (sum, i) {
      double precio = (i['precio_venta'] as num).toDouble();
      bool esDom = i['es_domicilio'] == true;
      // Si hay descuento global en dinero, ignoramos el descuento por ítem para aplicarlo al total
      double desc =
          (esDom || (_aplicarDescuentoGlobal && _descuentoGlobalPct < 0))
          ? 0
          : (_aplicarDescuentoGlobal
                ? _descuentoGlobalPct
                : (i['descuento'] ?? 0).toDouble());
      double precioFinal = precio - (precio * (desc / 100));
      return sum + (precioFinal * (i['cantidad'] as num).toDouble());
    });

    // 2. Si el descuento global es en dinero fijo (viene negativo), se lo restamos directamente al total final
    double totalCalculado = subtotalBruto;
    if (_aplicarDescuentoGlobal && _descuentoGlobalPct < 0) {
      double montoDescuentoFijo = _descuentoGlobalPct
          .abs(); // Lo volvemos positivo para restar
      totalCalculado = subtotalBruto - montoDescuentoFijo;
      if (totalCalculado < 0) totalCalculado = 0; // Evita totales negativos
    }
    return Container(
      padding: const EdgeInsets.all(12), 
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        border: const Border(top: BorderSide(color: Colors.black12)),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 10, offset: const Offset(0, -2))]
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children:[
        Row(children: [
          Expanded(
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: _aplicarDescuentoGlobal ? Colors.red.shade100 : Colors.orange.shade50,
                foregroundColor: _aplicarDescuentoGlobal ? Colors.red : Colors.orange.shade900,
                elevation: 0, side: BorderSide(color: _aplicarDescuentoGlobal ? Colors.red : Colors.orange),
                shape: const StadiumBorder(),
              ),
              icon: const Icon(Icons.percent, size: 14), 
              label: Text(_aplicarDescuentoGlobal ? "G. Activo" : "Descuento", style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold)), 
              onPressed: () => _mostrarDialogoDescuento()
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade50, foregroundColor: Colors.blue.shade900,
                elevation: 0, side: const BorderSide(color: Colors.blue),
                shape: const StadiumBorder(),
              ),
              icon: const Icon(Icons.motorcycle, size: 14), 
              label: const Text("Domicilio/envío", style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold)), 
              onPressed: () => _mostrarDialogoDomicilio()
            ),
          ),
        ]),
        const SizedBox(height: 12),
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children:[
          const Text('TOTAL:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.blueGrey)),
          Text('\$${totalCalculado.toStringAsFixed(0)}', style: const TextStyle(fontWeight: FontWeight.w900, color: Color.fromARGB(255, 52, 193, 57), fontSize: 20))
        ]),
        const SizedBox(height: 10),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF0D47A1), 
            minimumSize: const Size(double.infinity, 50), 
            elevation: 3,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))
          ),
          onPressed: carrito.isEmpty ? null : () => _validarYProcesarVenta(totalCalculado),
          child: const Text('PROCESAR VENTA', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16)),
        )
      ]),
    );
  }

  void _mostrarDialogoDomicilio() {
    TextEditingController domCtrl = TextEditingController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final isOscuro =
            Theme.of(ctx).brightness == Brightness.dark;

        return AnimatedPadding(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          padding: MediaQuery.of(ctx).viewInsets +
              const EdgeInsets.all(20),
          child: Center(
            child: Material(
              color: Theme.of(ctx).cardColor,
              borderRadius: BorderRadius.circular(20),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 450,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [

                        /// TITULO
                        Row(
                          children: [
                            Icon(
                              Icons.motorcycle,
                              color: isOscuro
                                  ? Colors.cyanAccent
                                  : Colors.blue,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                "Añadir Domicilio/envío",
                                style: TextStyle(
                                  fontSize: 28,
                                  color: isOscuro
                                      ? Colors.white
                                      : Colors.black,
                                ),
                              ),
                            ),
                          ],
                        ),

                        const SizedBox(height: 25),

                        /// CAMPO
                        TextField(
                          controller: domCtrl,
                          autofocus: true,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: "Valor del domicilio",
                            prefixText: "\$ ",
                            border: OutlineInputBorder(
                              borderRadius:
                                  BorderRadius.circular(10),
                            ),
                          ),
                        ),

                        const SizedBox(height: 25),

                        /// BOTONES
                        Row(
                          mainAxisAlignment:
                              MainAxisAlignment.end,
                          children: [
                            TextButton(
                              onPressed: () {
                                Navigator.pop(ctx);
                              },
                              child: const Text("CANCELAR"),
                            ),
                            const SizedBox(width: 10),
                            ElevatedButton(
                              onPressed: () {
                                double val =
                                    double.tryParse(
                                            domCtrl.text) ??
                                        0;

                                if (val > 0) {
                                  setState(() {
                                    carrito.removeWhere(
                                        (i) =>
                                            i['es_domicilio'] ==
                                            true);

                                    carrito.add({
                                      'id': -1,
                                      'cart_id':
                                          'domicilio',
                                      'nombre':
                                          'Domicilio',
                                      'precio_venta':
                                          val,
                                      'cantidad': 1,
                                      'es_domicilio':
                                          true,
                                      'descuento':
                                          0.0,
                                    });
                                  });
                                }

                                Navigator.pop(ctx);
                              },
                              child: const Text("AÑADIR"),
                            ),
                          ],
                        )
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
  
  void _mostrarDialogoDescuento() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _DialogoDescuentoCart(
        carritoActual: carrito,
        productosOriginales: productos,
        globalInicial: _aplicarDescuentoGlobal,
        pctInicial: _descuentoGlobalPct,
        onAplicar: (individuales, global, pct) {
          setState(() {
            _aplicarDescuentoGlobal = global;
            _descuentoGlobalPct = pct;

            if (!global) {
              // 1. REUNIFICAR PRODUCTOS DIVIDIDOS PREVIAMENTE RESTAURANDO SU DESCUENTO ORIGINAL DE INVENTARIO
              List<Map<String, dynamic>> carritoLimpio = [];
              for (var item in carrito) {
                var prodBase = productos.firstWhere(
                  (p) => p['id'] == item['id'],
                  orElse: () => {},
                );
                double descInventario = prodBase.isNotEmpty
                    ? (prodBase['descuento'] ?? 0).toDouble()
                    : 0.0;

                if (item['cart_id'].toString().contains('_desc_')) {
                  String idBase = item['cart_id']
                      .toString()
                      .split('_desc_')
                      .first;
                  int idxBase = carritoLimpio.indexWhere(
                    (x) => x['cart_id'].toString() == idBase,
                  );
                  if (idxBase != -1) {
                    carritoLimpio[idxBase]['cantidad'] += item['cantidad'];
                  } else {
                    var restaurado = Map<String, dynamic>.from(item);
                    restaurado['cart_id'] = idBase;
                    restaurado['descuento'] = descInventario;
                    carritoLimpio.add(restaurado);
                  }
                } else {
                  var limpio = Map<String, dynamic>.from(item);
                  limpio['descuento'] =
                      descInventario; // Restaura su descuento original de inventario, nunca 0.0 arbitrario
                  carritoLimpio.add(limpio);
                }
              }

              // 2. APLICAR DESCUENTOS MANUALES DEL MODAL SIN CORROMPER LOS DEMÁS
              List<Map<String, dynamic>> nuevoCarrito = [];
              for (var item in carritoLimpio) {
                var discData = individuales.firstWhere(
                  (d) => d['cart_id'] == item['cart_id'],
                  orElse: () => {},
                );

                if (discData.isNotEmpty) {
                  int qtyOriginal = item['cantidad'];
                  int qtyDesc = discData['qty'];
                  double pctDesc = discData['desc'];

                  if (qtyDesc < qtyOriginal) {
                    item['cantidad'] = qtyOriginal - qtyDesc;
                    nuevoCarrito.add(item);

                    var itemConDesc = Map<String, dynamic>.from(item);
                    itemConDesc['cantidad'] = qtyDesc;
                    itemConDesc['descuento'] = pctDesc;
                    itemConDesc['cart_id'] = "${item['cart_id']}_desc_$pctDesc";
                    nuevoCarrito.add(itemConDesc);
                  } else {
                    item['descuento'] = pctDesc;
                    nuevoCarrito.add(item);
                  }
                } else {
                  nuevoCarrito.add(
                    item,
                  ); // Conserva el descuento original de inventario
                }
              }
              carrito = nuevoCarrito;
            }
          });
        },
      ),
    );
  }
  
  Widget _construirFotoConEtiqueta(Map<String, dynamic> p, int columnas) {
    double descPct = (p['descuento'] ?? 0).toDouble();
    String fotoPath = p['foto_path']?.toString() ?? "";
    // 🔥 corto: true para que en la tarjeta solo salga la fecha (sin hora)
    String? hastaFecha = formatearVencimientoDescuento(
      p['fecha_fin_descuento'],
      corto: true,
    );
    String textoEtiqueta = hastaFecha != null 
        ? "-${_formatDesc(descPct)}% $hastaFecha" 
        : "-${_formatDesc(descPct)}%";

    return SizedBox(
      width: double.infinity,
      height: double.infinity,
      child: Stack(
        fit: StackFit.expand, 
        children: [
          _foto(p['id'], fotoPath),
          if (descPct > 0)
            Positioned(
              top: 8,
              left: 0,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: const BoxDecoration(
                  color: Colors.red,
                  borderRadius: BorderRadius.only(topRight: Radius.circular(10), bottomRight: Radius.circular(10)),
                  boxShadow: [BoxShadow(color: Colors.black26, blurRadius: 4)]
                ),
                child: Text(
                  textoEtiqueta,
                  style: TextStyle(
                    color: Colors.white, 
                    fontWeight: FontWeight.w900, 
                    fontSize: columnas >= 5 ? 8 : 10,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _foto(int id, String data) {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    if (data.isEmpty) {
      return Container(
        color: isOscuro ? Colors.white.withOpacity(0.05) : Colors.grey.shade100, 
        child: const Icon(Icons.image, color: Colors.grey, size: 30)
      );
    }
    
    try {
      String? rutaLegible = _obtenerRutaFisicaLegibleSync(data);
      if (rutaLegible != null) {
        return Image.file(
          File(rutaLegible),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          gaplessPlayback: true,
          errorBuilder: (c, e, s) {
            // Si la foto física guardada falla al abrirse por permisos, mostramos la versión web
            if (data.startsWith('http')) {
              return Image.network(optimizarUrlCloudinary(data, width: 400), fit: BoxFit.cover);
            }
            return const Icon(Icons.broken_image);
          },
        );
      }

      if (data.startsWith('http')) {
        String urlOptimizada = optimizarUrlCloudinary(data, width: 400); 
        return Image.network(
          urlOptimizada,
          fit: BoxFit.cover, 
          width: double.infinity, 
          height: double.infinity, 
          gaplessPlayback: true, 
          errorBuilder: (c, e, s) => const Icon(Icons.broken_image)
        );
      }
      
      if (data.length > 500) {
        _fotoCache[id] ??= base64Decode(data);
        return Image.memory(
          _fotoCache[id]!, 
          fit: BoxFit.cover, 
          width: double.infinity, 
          height: double.infinity, 
          gaplessPlayback: true, 
          errorBuilder: (c, e, s) => const Icon(Icons.broken_image)
        );
      }
    } catch (e) {}
    
    return const Icon(Icons.broken_image, color: Colors.red);
  }

  Widget _construirVistaProductos(int columnas, bool esHorizontal) {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    bool buscandoActivo = _estaBuscando && _searchCtrl.text.trim().isNotEmpty;

    // 🔥 El cartel morado se renderiza siempre arriba, exista o no inventario
    return Column(
      children: [
        _buildBannerFidelidadPendiente(),
        Expanded(
          child: () {
            // ⏳ Mientras conecta con la nube en un inicio limpio, muestra cargando y no "sin productos"
            if (_cargandoInicial && productos.isEmpty) {
              return Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    CircularProgressIndicator(
                      color: isOscuro
                          ? Colors.cyanAccent
                          : const Color(0xFF0D47A1),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      "Cargando tus productos...",
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: isOscuro ? Colors.white70 : Colors.black54,
                      ),
                    ),
                  ],
                ),
              );
            }

            if (productos.isEmpty) {
              return Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(25.0),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.inventory_2_rounded,
                        size: 75,
                        color: isOscuro
                            ? Colors.white24
                            : Colors.blueGrey.withOpacity(0.3),
                      ),
                      const SizedBox(height: 20),
                      Text(
                        "¡Hola! Empieza a crear tus productos desde la sección de inventario",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: isOscuro ? Colors.white70 : Colors.black54,
                        ),
                      ),
                      const SizedBox(height: 20),
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: isOscuro
                              ? Colors.cyanAccent.shade700
                              : const Color(0xFF0D47A1),
                          foregroundColor: isOscuro
                              ? Colors.black
                              : Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 22,
                            vertical: 14,
                          ),
                        ),
                        onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const PantallaInventario(),
                          ),
                        ).then((_) => _cargar()),
                        icon: const Icon(Icons.add_shopping_cart_rounded),
                        label: const Text(
                          "IR A INVENTARIO",
                          style: TextStyle(fontWeight: FontWeight.w900),
                        ),
                      ),
                      const SizedBox(height: 25),
                      if (!_esPremium && widget.esAdmin)
                        const AnuncioNativoWidget(
                          key: ValueKey('admob_native_empty_key'),
                        ),
                    ],
                  ),
                ),
              );
            }

            // 🔥 Si está buscando y no hay resultados coincidentes
            if (filtrados.isEmpty) {
              return Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.search_off_rounded,
                      size: 65,
                      color: Colors.grey.shade400,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'No se encontraron coincidencias para "${_searchCtrl.text}"',
                      style: TextStyle(
                        color: isOscuro ? Colors.white60 : Colors.black54,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              );
            }

            Map<String, List<Map<String, dynamic>>> grupos = {
              '_sin_categoria': [],
            };
            Map<String, String> catNormalizadas = {};

            for (var cat in categorias) {
              String nombreReal = cat['nombre'].toString();
              grupos[nombreReal] = [];
              catNormalizadas[nombreReal.trim().toLowerCase()] = nombreReal;
            }

            for (var p in filtrados) {
              String? catProd = p['categoria']?.toString().trim();
              String? catClave = (catProd != null)
                  ? catNormalizadas[catProd.toLowerCase()]
                  : null;

              if (catClave != null && grupos.containsKey(catClave)) {
                grupos[catClave]!.add(p);
              } else {
                grupos['_sin_categoria']!.add(p);
              }
            }

            Widget construirTarjeta(
              BuildContext context,
              Map<String, dynamic> p,
            ) {
              bool select = carrito.any((item) => item['id'] == p['id']);
              double precioOriginal = (p['precio_venta'] as num).toDouble();
              double desc = (p['descuento'] ?? 0).toDouble();
              double precioFinal =
                  precioOriginal - (precioOriginal * (desc / 100));
              bool modoSacarActivo =
                  p['categoria'] != null &&
                  _categoriasEnModoEliminacion.contains(p['categoria']);

              return Card(
                key: ValueKey(p['id']),
                elevation: select ? 8 : 2,
                clipBehavior: Clip.antiAlias,
                color: Theme.of(context).cardColor,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: select
                        ? (isOscuro
                              ? Colors.cyanAccent
                              : const Color(0xFF0D47A1))
                        : Colors.transparent,
                    width: 1.5,
                  ),
                ),
                child: Stack(
                  children: [
                    InkWell(
                      onTap: () {
                        List<dynamic> gruposVariantes = [];
                        if (p['variantes'] != null &&
                            p['variantes'].toString().length > 5) {
                          try {
                            var dec = jsonDecode(p['variantes']);
                            if (dec.isNotEmpty && !dec[0].containsKey('grupo'))
                              gruposVariantes = [
                                {'grupo': 'Opciones', 'opciones': dec},
                              ];
                            else
                              gruposVariantes = dec;
                          } catch (e) {}
                        }
                        if (gruposVariantes.isNotEmpty) {
                          showModalBottomSheet(
                            context: context,
                            isScrollControlled: true,
                            backgroundColor: Colors.transparent,
                            builder: (_) => _DialogoVariantes(
                              producto: p,
                              gruposVariantes: gruposVariantes,
                              onAceptar: (cantidades) {
                                cantidades.forEach((key, qty) {
                                  if (qty > 0) {
                                    List<String> partes = key.split('_');
                                    int gIdx = int.parse(partes[0]);
                                    int oIdx = int.parse(partes[1]);
                                    var o =
                                        gruposVariantes[gIdx]['opciones'][oIdx];
                                    _actualizarCarrito(
                                      p,
                                      qty,
                                      cartId: "${p['id']}_$key",
                                      variantData: {
                                        'nombre':
                                            "${p['nombre']} - ${o['nombre']}",
                                        'es_variante': true,
                                        'g_index': gIdx,
                                        'o_index': oIdx,
                                        'stock_real': o['stock'],
                                      },
                                    );
                                  }
                                });
                              },
                            ),
                          );
                        } else
                          _actualizarCarrito(p, 1, cartId: p['id'].toString());
                      },
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: _construirFotoConEtiqueta(p, columnas),
                          ),
                          Padding(
                            padding: const EdgeInsets.all(4.0),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  p['nombre'],
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: columnas >= 5 ? 9 : 12,
                                  ),
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (desc > 0)
                                  Text(
                                    '\$$precioOriginal',
                                    style: TextStyle(
                                      color: isOscuro
                                          ? Colors.redAccent.shade100
                                          : Colors.red,
                                      fontSize: 10,
                                      decoration: TextDecoration.lineThrough,
                                    ),
                                  ),
                                Text(
                                  '\$${precioFinal.toStringAsFixed(0)}',
                                  style: TextStyle(
                                    color: desc > 0
                                        ? (isOscuro
                                              ? Colors.greenAccent
                                              : Colors.green)
                                        : (isOscuro
                                              ? Colors.cyanAccent
                                              : const Color(0xFF0D47A1)),
                                    fontWeight: FontWeight.bold,
                                    fontSize: columnas >= 5 ? 9 : 13,
                                  ),
                                ),

                                // 🔍 DESPLEGABLE DE VARIANTES COINCIDENTES EN LA BÚSQUEDA
                                Builder(
                                  builder: (context) {
                                    String qBusqueda = _searchCtrl.text
                                        .trim()
                                        .toLowerCase();
                                    if (!_estaBuscando ||
                                        qBusqueda.isEmpty ||
                                        p['variantes'] == null ||
                                        p['variantes'].toString().length <= 5) {
                                      return const SizedBox.shrink();
                                    }

                                    List<Map<String, dynamic>>
                                    variantesCoincidentes = [];
                                    try {
                                      var dec = jsonDecode(
                                        p['variantes'].toString(),
                                      );
                                      if (dec is List) {
                                        for (var g in dec) {
                                          if (g is Map) {
                                            String grupoNom = (g['grupo'] ?? '')
                                                .toString();
                                            List opciones =
                                                (g['opciones'] is List)
                                                ? g['opciones']
                                                : [];
                                            for (var o in opciones) {
                                              if (o is Map) {
                                                String opcNom =
                                                    (o['nombre'] ?? '')
                                                        .toString();
                                                if (opcNom
                                                        .toLowerCase()
                                                        .contains(qBusqueda) ||
                                                    grupoNom
                                                        .toLowerCase()
                                                        .contains(qBusqueda)) {
                                                  variantesCoincidentes.add({
                                                    'grupo': grupoNom,
                                                    'nombre': opcNom,
                                                    'stock':
                                                        (o['stock'] as num?)
                                                            ?.toInt() ??
                                                        0,
                                                  });
                                                }
                                              }
                                            }
                                          }
                                        }
                                      }
                                    } catch (_) {}

                                    if (variantesCoincidentes.isEmpty)
                                      return const SizedBox.shrink();

                                    return Container(
                                      margin: const EdgeInsets.only(
                                        top: 4,
                                        bottom: 2,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isOscuro
                                            ? Colors.cyanAccent.withOpacity(
                                                0.12,
                                              )
                                            : Colors.blue.shade50,
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: isOscuro
                                              ? Colors.cyanAccent.withOpacity(
                                                  0.3,
                                                )
                                              : Colors.blue.shade200,
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: variantesCoincidentes
                                            .take(2)
                                            .map((v) {
                                              int stVar = v['stock'] as int;
                                              return Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      vertical: 1,
                                                    ),
                                                child: Text(
                                                  "🔹 ${v['nombre']} (Stock: $stVar)",
                                                  style: TextStyle(
                                                    fontSize:
                                                        (columnas >= 5 ? 8 : 10)
                                                            .toDouble(),
                                                    fontWeight: FontWeight.bold,
                                                    color: stVar <= 0
                                                        ? Colors.redAccent
                                                        : (isOscuro
                                                              ? Colors
                                                                    .cyanAccent
                                                              : const Color(
                                                                  0xFF0D47A1,
                                                                )),
                                                  ),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              );
                                            })
                                            .toList(),
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      top: 5,
                      right: 5,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (widget.esAdmin && modoSacarActivo)
                            InkWell(
                              onTap: () => _confirmarSacarDeCategoria(p),
                              child: Container(
                                margin: const EdgeInsets.only(right: 5),
                                padding: const EdgeInsets.all(6),
                                decoration: const BoxDecoration(
                                  color: Colors.redAccent,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.close_rounded,
                                  color: Colors.white,
                                  size: 16,
                                ),
                              ),
                            ),
                          InkWell(
                            onTap: () => _mostrarDetalleProducto(p),
                            child: Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color: Colors.black.withOpacity(0.6),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.remove_red_eye,
                                color: Colors.white,
                                size: 16,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }

            bool mostrarBanner =
                widget.esAdmin && _mostrarAvisoReorganizar && !buscandoActivo;
            int offsetTopItems = 0;
            if (mostrarBanner) offsetTopItems++;
            if (widget.esAdmin && !buscandoActivo) offsetTopItems++;

            return RawScrollbar(
              controller: _mainScroll,
              thumbVisibility: true,
              thickness: 7,
              radius: const Radius.circular(10),
              thumbColor: isOscuro
                  ? Colors.cyanAccent.withOpacity(0.7)
                  : const Color(0xFF0D47A1).withOpacity(0.7),
              interactive: true,
              child: ReorderableListView(
                  scrollController: _mainScroll,
                  physics: const BouncingScrollPhysics(),
                  buildDefaultDragHandles: false,
                  proxyDecorator:
                      (Widget child, int index, Animation<double> animation) {
                        return AnimatedBuilder(
                          animation: animation,
                          builder: (BuildContext context, Widget? childWidget) {
                            final double animValue = Curves.easeInOut.transform(
                              animation.value,
                            );
                            final double elevation = ui.lerpDouble(
                              0,
                              8,
                              animValue,
                            )!;
                            return Material(
                              elevation: elevation,
                              color: Colors.transparent,
                              shadowColor: Colors.black.withOpacity(0.35),
                              child: childWidget ?? child,
                            );
                          },
                          child: child,
                        );
                      },
                  onReorderStart: (int index) {
                    setState(() {
                      for (var c in categorias) {
                        categoriasExpandidas[c['nombre']] = false;
                      }
                    });
                  },
                  onReorderEnd: (int index) {
                    setState(() {
                      categoriasExpandidas = Map<String, bool>.from(
                        _categoriasExpandidasBackup,
                      );
                    });
                  },
                  onReorder: (oldIndex, newIndex) {
                    if (oldIndex < offsetTopItems || newIndex < offsetTopItems)
                      return;
                    if (oldIndex >= offsetTopItems + categorias.length) return;

                    if (newIndex > oldIndex) newIndex -= 1;

                    int oldCatIdx = oldIndex - offsetTopItems;
                    int newCatIdx = newIndex - offsetTopItems;

                    if (newCatIdx >= categorias.length)
                      newCatIdx = categorias.length - 1;

                    setState(() {
                      final cat = categorias.removeAt(oldCatIdx);
                      categorias.insert(newCatIdx, cat);
                      categoriasExpandidas = Map<String, bool>.from(
                        _categoriasExpandidasBackup,
                      );
                    });
                    _guardarOrdenCategorias();
                  },
                  children: [
                    if (mostrarBanner)
                      Container(
                        key: const ValueKey('banner_info'),
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          vertical: 6,
                          horizontal: 10,
                        ),
                        color: isOscuro
                            ? Colors.white.withOpacity(0.05)
                            : Colors.blueGrey.shade50,
                        child: Row(
                          children: [
                            const Icon(
                              Icons.touch_app,
                              size: 14,
                              color: Colors.blueGrey,
                            ),
                            const SizedBox(width: 8),
                            const Expanded(
                              child: Text(
                                "Mantén presionado para reordenar productos",
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.blueGrey,
                                ),
                              ),
                            ),
                            InkWell(
                              onTap: () => setState(
                                () => _mostrarAvisoReorganizar = false,
                              ),
                              child: const Icon(
                                Icons.close,
                                size: 16,
                                color: Colors.grey,
                              ),
                            ),
                          ],
                        ),
                      ),

                    if (widget.esAdmin && !buscandoActivo)
                      Padding(
                        key: const ValueKey('btn_crear_cat'),
                        padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: isOscuro
                                ? Colors.white10
                                : Colors.blue.shade50,
                            foregroundColor: isOscuro
                                ? Colors.cyanAccent
                                : const Color(0xFF0D47A1),
                            elevation: 0,
                            side: BorderSide(
                              color: isOscuro
                                  ? Colors.white24
                                  : Colors.blue.shade200,
                            ),
                          ),
                          onPressed: () => _mostrarModalCrearCategoria(),
                          icon: const Icon(Icons.create_new_folder),
                          label: const Text(
                            "Crear Nueva Categoría",
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                        ),
                      ),

                    // BLOQUES DE CATEGORÍAS
                    ...categorias.asMap().entries.map((entry) {
                      int idx = entry.key;
                      var cat = entry.value;
                      String nombre = cat['nombre'];

                      // 🔥 AL BUSCAR: Se expanden automáticamente las que tienen productos
                      bool isExpanded = buscandoActivo
                          ? true
                          : (categoriasExpandidas[nombre] ?? true);
                      bool isActivo = cat['activo'] == 1;
                      int globalIndex = offsetTopItems + idx;
                      bool removalMode = _categoriasEnModoEliminacion.contains(
                        nombre,
                      );
                      List<Map<String, dynamic>> prodsEnCat =
                        grupos[nombre] ?? [];

                      if (!widget.esAdmin && !isActivo)
                        return SizedBox.shrink(
                          key: ValueKey('cat_hide_${cat['id']}'),
                        );

                      // 🔥 SI ESTAMOS BUSCANDO Y LA CATEGORÍA NO TIENE COINCIDENCIAS, SE OCULTA COMPLETAMENTE
                      if (buscandoActivo && prodsEnCat.isEmpty) {
                        return SizedBox.shrink(
                          key: ValueKey('cat_empty_search_${cat['id']}'),
                        );
                      }

                      return Container(
                        key: ValueKey('cat_${cat['id']}'),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            GestureDetector(
                              onTap: () => setState(
                                () =>
                                    categoriasExpandidas[nombre] = !isExpanded,
                              ),
                              child: Container(
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: isOscuro
                                      ? const Color.fromARGB(255, 33, 40, 63)
                                      : const Color.fromARGB(84, 168, 209, 251),
                                  borderRadius: BorderRadius.circular(16),
                                  boxShadow: [
                                    if (!isOscuro)
                                      BoxShadow(
                                        color: Colors.black.withOpacity(0.08),
                                        blurRadius: 8,
                                        offset: const Offset(0, 3),
                                      ),
                                  ],
                                  border: Border.all(
                                    color: isOscuro
                                        ? const Color.fromARGB(
                                            213,
                                            49,
                                            162,
                                            227,
                                          )
                                        : const Color.fromARGB(
                                            255,
                                            103,
                                            153,
                                            234,
                                          ),
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 12,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        isExpanded
                                            ? Icons.folder_open_rounded
                                            : Icons.folder_rounded,
                                        color: isActivo
                                            ? (isOscuro
                                                  ? Colors.cyanAccent
                                                  : const Color(0xFF0D47A1))
                                            : Colors.grey,
                                        size: 26,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          nombre,
                                          style: TextStyle(
                                            fontWeight: FontWeight.w900,
                                            fontSize: 15,
                                            color: isActivo
                                                ? (isOscuro
                                                      ? Colors.white
                                                      : Colors.black87)
                                                : Colors.grey,
                                          ),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (widget.esAdmin &&
                                              !buscandoActivo) ...[
                                            SizedBox(
                                              height: 24,
                                              width: 38,
                                              child: Transform.scale(
                                                scale: 0.7,
                                                child: Switch(
                                                  value: isActivo,
                                                  activeColor: Colors.green,
                                                  materialTapTargetSize:
                                                      MaterialTapTargetSize
                                                          .shrinkWrap,
                                                  onChanged: (v) =>
                                                      _cambiarEstadoCategoria(
                                                        cat['id'],
                                                        v,
                                                      ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            SizedBox(
                                              width: 24,
                                              child: PopupMenuButton<String>(
                                                icon: const Icon(
                                                  Icons.more_vert,
                                                  color: Colors.grey,
                                                  size: 22,
                                                ),
                                                padding: EdgeInsets.zero,
                                                constraints:
                                                    const BoxConstraints(),
                                                onSelected: (val) {
                                                  if (val == 'edit')
                                                    _mostrarModalCrearCategoria(
                                                      categoriaAEditar: cat,
                                                    );
                                                  else if (val == 'delete')
                                                    _confirmarEliminarCategoria(
                                                      cat['id'],
                                                      nombre,
                                                    );
                                                  else if (val == 'share')
                                                    _mostrarDialogoCompartirCategoria(
                                                      nombre,
                                                      grupos[nombre] ?? [],
                                                    );
                                                },
                                                itemBuilder: (ctx) => [
                                                  const PopupMenuItem(
                                                    value: 'edit',
                                                    child: Row(
                                                      children: [
                                                        Icon(
                                                          Icons.edit,
                                                          size: 16,
                                                          color: Colors
                                                              .orangeAccent,
                                                        ),
                                                        SizedBox(width: 8),
                                                        Text(
                                                          "Editar",
                                                          style: TextStyle(
                                                            fontSize: 13,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  const PopupMenuItem(
                                                    value: 'delete',
                                                    child: Row(
                                                      children: [
                                                        Icon(
                                                          Icons.delete_outline,
                                                          size: 16,
                                                          color:
                                                              Colors.redAccent,
                                                        ),
                                                        SizedBox(width: 8),
                                                        Text(
                                                          "Eliminar",
                                                          style: TextStyle(
                                                            fontSize: 13,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  const PopupMenuItem(
                                                    value: 'share',
                                                    child: Row(
                                                      children: [
                                                        Icon(
                                                          Icons.share,
                                                          size: 16,
                                                          color:
                                                              Colors.blueAccent,
                                                        ),
                                                        SizedBox(width: 8),
                                                        Text(
                                                          "Compartir",
                                                          style: TextStyle(
                                                            fontSize: 13,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                          const SizedBox(width: 4),
                                          if (widget.esAdmin &&
                                              !buscandoActivo) ...[
                                            const SizedBox(width: 2),
                                            StatefulBuilder(
                                              builder: (context, setInnerState) {
                                                Timer? preDragTimer;
                                                return Listener(
                                                  onPointerDown: (_) {
                                                    preDragTimer = Timer(
                                                      const Duration(
                                                        milliseconds: 250,
                                                      ),
                                                      () {
                                                        if (mounted) {
                                                          setState(() {
                                                            _categoriasExpandidasBackup =
                                                                Map<
                                                                  String,
                                                                  bool
                                                                >.from(
                                                                  categoriasExpandidas,
                                                                );
                                                            categoriasExpandidas[nombre] =
                                                                false;
                                                          });
                                                        }
                                                      },
                                                    );
                                                  },
                                                  onPointerUp: (_) {
                                                    if (preDragTimer != null &&
                                                        preDragTimer!
                                                            .isActive) {
                                                      preDragTimer!.cancel();
                                                      setState(
                                                        () =>
                                                            categoriasExpandidas[nombre] =
                                                                !isExpanded,
                                                      );
                                                    }
                                                  },
                                                  onPointerCancel: (_) {
                                                    if (preDragTimer != null &&
                                                        preDragTimer!.isActive)
                                                      preDragTimer!.cancel();
                                                  },
                                                  child: Tooltip(
                                                    message:
                                                        "Mantén presionado para arrastrar",
                                                    triggerMode:
                                                        TooltipTriggerMode.tap,
                                                    preferBelow: true,
                                                    decoration: BoxDecoration(
                                                      color: isOscuro
                                                          ? Colors.cyanAccent
                                                          : const Color(
                                                              0xFF0D47A1,
                                                            ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            8,
                                                          ),
                                                      boxShadow: const [
                                                        BoxShadow(
                                                          color: Colors.black26,
                                                          blurRadius: 4,
                                                          offset: Offset(0, 2),
                                                        ),
                                                      ],
                                                    ),
                                                    textStyle: TextStyle(
                                                      color: isOscuro
                                                          ? Colors.black
                                                          : Colors.white,
                                                      fontWeight:
                                                          FontWeight.w900,
                                                      fontSize: 12,
                                                    ),
                                                    showDuration:
                                                        const Duration(
                                                          seconds: 2,
                                                        ),
                                                    child: ReorderableDelayedDragStartListener(
                                                      index: globalIndex,
                                                      child: const Padding(
                                                        padding:
                                                            EdgeInsets.only(
                                                              left: 4.0,
                                                              right: 2.0,
                                                              top: 6.0,
                                                              bottom: 6.0,
                                                            ),
                                                        child: Icon(
                                                          Icons
                                                              .swap_vert_rounded,
                                                          color: Colors.grey,
                                                          size: 24,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                          ],
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            if (isExpanded) ...[
                              if (prodsEnCat.isEmpty)
                                const Padding(
                                  padding: EdgeInsets.all(20),
                                  child: Center(
                                    child: Text(
                                      "Sin productos",
                                      style: TextStyle(
                                        color: Colors.grey,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                )
                              else
                                widget.esAdmin && !buscandoActivo
                                    ? ReorderableGridView.builder(
                                        key: PageStorageKey('grid_$nombre'),
                                        physics:
                                            const NeverScrollableScrollPhysics(),
                                        shrinkWrap: true,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 8,
                                        ),
                                        gridDelegate:
                                            SliverGridDelegateWithFixedCrossAxisCount(
                                              crossAxisCount: columnas,
                                              childAspectRatio: columnas == 1
                                                  ? 1.0
                                                  : 0.72,
                                              crossAxisSpacing: 8,
                                              mainAxisSpacing: 8,
                                            ),
                                        itemCount: prodsEnCat.length,
                                        onReorder: (oldIdx, newIdx) =>
                                          _onReorderCategoria(
                                            prodsEnCat, // 👈 Pasa la lista segura directamente sin operadores '!'
                                            oldIdx,
                                            newIdx,
                                          ),
                                        itemBuilder: (ctx, i) =>
                                            construirTarjeta(
                                              ctx,
                                              prodsEnCat[i],
                                            ),
                                      )
                                    : GridView.builder(
                                        physics:
                                            const NeverScrollableScrollPhysics(),
                                        shrinkWrap: true,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 8,
                                        ),
                                        gridDelegate:
                                            SliverGridDelegateWithFixedCrossAxisCount(
                                              crossAxisCount: columnas,
                                              childAspectRatio: columnas == 1
                                                  ? 1.0
                                                  : 0.72,
                                              crossAxisSpacing: 8,
                                              mainAxisSpacing: 8,
                                            ),
                                        itemCount: prodsEnCat.length,
                                        itemBuilder: (ctx, i) =>
                                            construirTarjeta(
                                              ctx,
                                              prodsEnCat[i],
                                            ),
                                      ),
                              if (widget.esAdmin && !buscandoActivo)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 6,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: isOscuro
                                                ? Colors.cyanAccent
                                                : const Color(0xFF0D47A1),
                                            side: BorderSide(
                                              color: isOscuro
                                                  ? Colors.white10
                                                  : Colors.grey.shade300,
                                            ),
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 10,
                                            ),
                                          ),
                                          onPressed: () =>
                                              _mostrarDialogoAnadirProductosExistentes(
                                                nombre,
                                              ),
                                          icon: const Icon(
                                            Icons.add_circle_outline_rounded,
                                            size: 18,
                                          ),
                                          label: const Text(
                                            "AÑADIR PRODUCTO",
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: removalMode
                                                ? Colors.redAccent
                                                : Colors.grey,
                                            side: BorderSide(
                                              color: removalMode
                                                  ? Colors.redAccent
                                                        .withOpacity(0.5)
                                                  : Colors.grey.shade300,
                                            ),
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 10,
                                            ),
                                          ),
                                          onPressed: () {
                                            setState(() {
                                              if (removalMode)
                                                _categoriasEnModoEliminacion
                                                    .remove(nombre);
                                              else
                                                _categoriasEnModoEliminacion
                                                    .add(nombre);
                                            });
                                          },
                                          icon: Icon(
                                            removalMode
                                                ? Icons.cancel_outlined
                                                : Icons
                                                      .remove_circle_outline_rounded,
                                            size: 18,
                                          ),
                                          label: Text(
                                            removalMode
                                                ? "CANCELAR"
                                                : "SACAR PRODUCTO",
                                            style: const TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                            const SizedBox(height: 15),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              child: Divider(
                                height: 1,
                                thickness: 1.5,
                                color: isOscuro
                                    ? Colors.white24
                                    : Colors.grey.shade400,
                              ),
                            ),
                            const SizedBox(height: 15),
                          ],
                        ),
                      );
                    }).toList(),

                    // OTROS PRODUCTOS (Solo se muestra si tiene productos)
                    if (grupos['_sin_categoria']!.isNotEmpty)
                      Container(
                        key: const ValueKey('grid_sin_cat'),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 12,
                              ),
                              child: Text(
                                "OTROS PRODUCTOS",
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 0.5,
                                  color: isOscuro
                                      ? Colors.white70
                                      : const Color(0xFF0D47A1),
                                ),
                              ),
                            ),
                            widget.esAdmin && !buscandoActivo
                                ? ReorderableGridView.builder(
                                    key: const PageStorageKey('rsincat'),
                                    physics:
                                        const NeverScrollableScrollPhysics(),
                                    shrinkWrap: true,
                                    padding: const EdgeInsets.all(10),
                                    gridDelegate:
                                        SliverGridDelegateWithFixedCrossAxisCount(
                                          crossAxisCount: columnas,
                                          childAspectRatio: columnas == 1
                                              ? 1.0
                                              : 0.72,
                                          crossAxisSpacing: 8,
                                          mainAxisSpacing: 8,
                                        ),
                                    itemCount: grupos['_sin_categoria']!.length,
                                    onReorder: (oldIdx, newIdx) =>
                                      _onReorderCategoria(
                                        grupos['_sin_categoria'] ??
                                            [], // 👈 Evita el error nulo
                                        oldIdx,
                                        newIdx,
                                      ),
                                    itemBuilder: (ctx, i) => construirTarjeta(
                                      ctx,
                                      grupos['_sin_categoria']![i],
                                    ),
                                  )
                                : GridView.builder(
                                    physics:
                                        const NeverScrollableScrollPhysics(),
                                    shrinkWrap: true,
                                    padding: const EdgeInsets.all(10),
                                    gridDelegate:
                                        SliverGridDelegateWithFixedCrossAxisCount(
                                          crossAxisCount: columnas,
                                          childAspectRatio: columnas == 1
                                              ? 1.0
                                              : 0.72,
                                          crossAxisSpacing: 8,
                                          mainAxisSpacing: 8,
                                        ),
                                    itemCount: grupos['_sin_categoria']!.length,
                                    itemBuilder: (ctx, i) => construirTarjeta(
                                      ctx,
                                      grupos['_sin_categoria']![i],
                                    ),
                                  ),
                            const SizedBox(height: 15),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              child: Divider(
                                height: 1,
                                thickness: 1,
                                color: isOscuro
                                    ? Colors.white.withOpacity(0.08)
                                    : Colors.grey.shade200,
                              ),
                            ),
                            const SizedBox(height: 15),
                          ],
                        ),
                      ),
                    if (!_esPremium && widget.esAdmin)
                      const AnuncioNativoWidget(
                        key: ValueKey('admob_native_ad_key'),
                      ),

                    const SizedBox(key: ValueKey('spacer_end'), height: 100),
                  ],
                ),
              ); // 👈 Cierra ReorderableListView y RawScrollbar (sin el Listener)
          }(),
        ),
      ],
    );
  }

  void _ampliarImagen(BuildContext context, dynamic imagenSource, String nombre) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(10),
        child: Stack(
          alignment: Alignment.center,
          children: [
            InteractiveViewer(
              minScale: 0.5,
              maxScale: 4.0,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(15),
                child: imagenSource is Uint8List 
                  ? Image.memory(imagenSource, fit: BoxFit.contain, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.white, size: 50))
                  : (imagenSource.toString().startsWith('http')
                      ? Image.network(imagenSource.toString(), fit: BoxFit.contain, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.white, size: 50))
                      : Image.file(File(imagenSource.toString()), fit: BoxFit.contain, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.white, size: 50))),
              ),
            ),
            Positioned(
              top: 10, right: 10,
              child: IconButton(
                icon: const Icon(Icons.close, color: Colors.white, size: 35),
                onPressed: () => Navigator.pop(ctx),
              ),
            ),
            Positioned(
              bottom: 20,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
                decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
                child: Text(nombre, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }
  
  void _abrirModalEditar() {
    setState(() {
      _nombreController.text = _nombreNegocio;
      _mostrarModalNombre = true;
    });
  }

  Widget _buildModalNombre() {
    return Scaffold(
      backgroundColor: Colors.black54,
      body: Center(
        child: SingleChildScrollView(
          child: Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
            child: Container(
              margin: const EdgeInsets.all(35),
              padding: const EdgeInsets.all(25),
              decoration: BoxDecoration(
                  color: const Color(0xFF1A1A1A),
                  borderRadius: BorderRadius.circular(25),
                  border: Border.all(color: Colors.white12)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text("NOMBRE DEL NEGOCIO",
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 20),
                  TextField(
                    controller: _nombreController,
                    style: const TextStyle(color: Colors.white),
                    textAlign: TextAlign.center,
                    autofocus: true,
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: Colors.white.withOpacity(0.05),
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(15),
                          borderSide: BorderSide.none),
                    ),
                  ),
                  const SizedBox(height: 20),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.orangeAccent,
                        minimumSize: const Size(double.infinity, 50)),
                    onPressed: () async {
                      String n = _nombreController.text.trim();
                      if (n.isEmpty) n = "MI NEGOCIO";
                      final p = await SharedPreferences.getInstance();
                      await p.setString('nombre_negocio', n);
                      setState(() {
                        _nombreNegocio = n;
                        _mostrarModalNombre = false;
                      });
                      if (FirebaseAuth.instance.currentUser != null) {
                        await ServicioNube.actualizarPerfilNegocioNube(n, _logoPath);
                      }
                    },
                    child: const Text("GUARDAR",
                        style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold)),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _mostrarModalNombre = false),
                    child: const Text("CANCELAR", style: TextStyle(color: Colors.white24)),
                  )
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DialogoVariantes extends StatefulWidget {
  final Map<String, dynamic> producto;
  final List<dynamic> gruposVariantes;
  final Function(Map<String, int>) onAceptar;
  const _DialogoVariantes({required this.producto, required this.gruposVariantes, required this.onAceptar});
  @override
  State<_DialogoVariantes> createState() => _DialogoVariantesState();
}

class _DialogoVariantesState extends State<_DialogoVariantes> {
  final Map<String, int> _cantidades = {};
  final Map<String, TextEditingController> _controllers = {};
  
  // 🔥 Ahora almacena directamente la imagen procesada lista para usar (URL o Bytes)
  final Map<String, dynamic> _fotosProcesadas = {}; 

  @override
  void initState() {
    super.initState();
    for (int g = 0; g < widget.gruposVariantes.length; g++) {
      var opciones = widget.gruposVariantes[g]['opciones'] ?? [];
      for (int o = 0; o < opciones.length; o++) {
        String key = "${g}_$o"; 
        _cantidades[key] = 0;
        _controllers[key] = TextEditingController(text: "0");
      }
    }
    _cargarFotosDeDB();
  }

  @override
  void dispose() {
    for (var ctrl in _controllers.values) ctrl.dispose();
    super.dispose();
  }

  void _updateQty(String key, int delta) {
    int current = _cantidades[key] ?? 0;
    int newQty = current + delta;
    if (newQty < 0) newQty = 0;
    setState(() {
      _cantidades[key] = newQty;
      _controllers[key]!.text = newQty.toString();
    });
  }

  Future<void> _cargarFotosDeDB() async {
    final prefs = await SharedPreferences.getInstance();
    String pathBoxi = prefs.getString('local_boxi_path') ?? "/storage/emulated/0/Pictures/Boxi";

    for (int gIdx = 0; gIdx < widget.gruposVariantes.length; gIdx++) {
      var opciones = widget.gruposVariantes[gIdx]['opciones'] ?? [];
      for (int oIdx = 0; oIdx < opciones.length; oIdx++) {
        String key = "${gIdx}_$oIdx";
        String fotoData = opciones[oIdx]['foto_path'] ?? "";
        
        if (fotoData.startsWith('http')) {
          // 🔥 MEJORA OFFLINE PARA VARIANTES: Busca variaciones y manda a descargar si falta
          String rawName = fotoData.split('/').last;
          String cleanRaw = rawName.split('?').first;
          String decodedName = Uri.decodeComponent(cleanRaw);
          
          if (!cleanRaw.contains('.')) cleanRaw += '.jpg';
          if (!decodedName.contains('.')) decodedName += '.jpg';
          
          List<File> posiblesArchivos = [
            File('$pathBoxi/Variantes/$decodedName'),
            File('$pathBoxi/$decodedName'),
            File('$pathBoxi/Variantes/$cleanRaw'),
            File('$pathBoxi/$cleanRaw'),
            File('$pathBoxi/Variantes/$rawName'),
            File('$pathBoxi/$rawName'),
          ];

          bool encontrado = false;
          for (File f in posiblesArchivos) {
            try {
              if (f.existsSync()) {
                f.readAsBytesSync(); // Prueba lectura
                _fotosProcesadas[key] = f.path;
                encontrado = true;
                break;
              }
            } catch (_) {}
          }

          if (encontrado) continue;
          
          // Si no la encuentra localmente, forzamos su descarga
          ServicioNube.descargarFotoIndividualEnSegundoPlano(fotoData, "$pathBoxi/Variantes");
        }
        
        if (fotoData.startsWith('http')) {
          _fotosProcesadas[key] = fotoData;
        } else if (fotoData.length > 500) {
          _fotosProcesadas[key] = await compute(decodificarBase64Aislado, fotoData);
        } else if (fotoData.isNotEmpty) {
          _fotosProcesadas[key] = fotoData; 
        }
      }
    }
    if (mounted) setState(() {});
  }

  void _ampliarImagen(BuildContext context, dynamic imagenSource, String nombre) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(10),
        child: Stack(
          alignment: Alignment.center,
          children: [
            InteractiveViewer(
              minScale: 0.5,
              maxScale: 4.0,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(15),
                // 🔥 ESCUDO ANTI-CRASHEO 404
                child: imagenSource is Uint8List 
                  ? Image.memory(imagenSource, fit: BoxFit.contain, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.white, size: 80))
                  : (imagenSource is String && imagenSource.startsWith('http')
                      ? Image.network(imagenSource, fit: BoxFit.contain, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.white, size: 80))
                      : Image.file(File(imagenSource.toString()), fit: BoxFit.contain, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.white, size: 80))),
              ),
            ),
            Positioned(top: 10, right: 10, child: IconButton(icon: const Icon(Icons.close, color: Colors.white, size: 35), onPressed: () => Navigator.pop(ctx))),
            Positioned(bottom: 20, child: Container(padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8), decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)), child: Text(nombre, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)))),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isOscuro = Theme.of(context).brightness == Brightness.dark;
    return Container(
      decoration: BoxDecoration(
        color: isOscuro ? const Color(0xFF1A1A2E) : Colors.white, 
        borderRadius: const BorderRadius.vertical(top: Radius.circular(25))
      ),
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 12),
          Container(width: 40, height: 4, decoration: BoxDecoration(color: isOscuro ? Colors.white24 : Colors.grey[300], borderRadius: BorderRadius.circular(10))),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(widget.producto['nombre'], style: TextStyle(fontWeight: FontWeight.w900, fontSize: 18, color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1))),
          ),
          const Divider(height: 1),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: widget.gruposVariantes.length,
              itemBuilder: (context, gIdx) {
                var grupo = widget.gruposVariantes[gIdx];
                List opciones = grupo['opciones'] ?? [];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: Text(grupo['grupo'].toString().toUpperCase(), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.blueGrey)),
                    ),
                    ...opciones.asMap().entries.where((entry) => entry.value['activo'] != false).map((entry) {
                      int oIdx = entry.key;
                      var o = entry.value;
                      String key = "${gIdx}_$oIdx";
                      dynamic fotoObj = _fotosProcesadas[key]; // 🔥 Dato procesado y seguro

                      return ListTile(
                        key: ValueKey("tile_$key"),
                        leading: GestureDetector(
                          onTap: () {
                            if (fotoObj != null) _ampliarImagen(context, fotoObj, o['nombre']);
                          },
                          child: Stack(
                            children: [
                              Container(
                                width: 45, height: 45,
                                decoration: BoxDecoration(
                                  color: Colors.grey[100], 
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.blue.shade100),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: fotoObj != null
                                    ? (fotoObj is Uint8List
                                        ? Image.memory(fotoObj, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.grey))
                                        : (fotoObj.toString().startsWith('http')
                                            ? Image.network(fotoObj.toString(), fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.grey)) // 👈 ESTO EVITA EL CRASHEO 404
                                            : Image.file(File(fotoObj.toString()), fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_,__,___) => const Icon(Icons.broken_image, color: Colors.grey))))
                                    : const Icon(Icons.image, color: Colors.grey),
                              ),
                              if (fotoObj != null)
                                Positioned(
                                  bottom: 0, right: 0,
                                  child: Container(decoration: const BoxDecoration(color: Colors.black45, borderRadius: BorderRadius.only(topLeft: Radius.circular(5))), child: const Icon(Icons.zoom_in, color: Colors.white, size: 12)),
                                ),
                            ],
                          ),
                        ),
                        title: Text(o['nombre'], style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: isOscuro ? Colors.white : Colors.black87)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(icon: const Icon(Icons.remove_circle_outline, color: Colors.red), onPressed: () => _updateQty(key, -1), constraints: const BoxConstraints(), padding: const EdgeInsets.all(8)),
                            SizedBox(
                              width: 40,
                              child: TextFormField(
                                controller: _controllers[key], keyboardType: TextInputType.number, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold),
                                decoration: const InputDecoration(isDense: true, border: InputBorder.none),
                                onChanged: (v) => _cantidades[key] = int.tryParse(v) ?? 0,
                              ),
                            ),
                            IconButton(icon: const Icon(Icons.add_circle_outline, color: Colors.green), onPressed: () => _updateQty(key, 1), constraints: const BoxConstraints(), padding: const EdgeInsets.all(8)),
                          ],
                        ),
                      );
                    }).toList(),
                  ],
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(20),
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0D47A1), minimumSize: const Size(double.infinity, 50), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
              onPressed: () { widget.onAceptar(_cantidades); Navigator.pop(context); },
              child: const Text("AÑADIR AL CARRITO", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }
}

class PantallaSolicitudes extends StatefulWidget {
  const PantallaSolicitudes({super.key});
  @override
  State<PantallaSolicitudes> createState() => _PantallaSolicitudesState();
}

class _PantallaSolicitudesState extends State<PantallaSolicitudes> {
  bool _procesando = false;

  String _obtenerTiempoRestante(Timestamp? expireAt) {
    if (expireAt == null) return "Sin fecha";
    final DateTime fechaExp = expireAt.toDate();
    final Duration diferencia = fechaExp.difference(DateTime.now());
    if (diferencia.isNegative) return "Expirado";
    if (diferencia.inDays > 0) {
      return "Expira en ${diferencia.inDays} ${diferencia.inDays == 1 ? 'día' : 'días'}";
    } else if (diferencia.inHours > 0) {
      return "Expira en ${diferencia.inHours} h";
    } else {
      return "Expira en ${diferencia.inMinutes} min";
    }
  }

  // 🚀 LOGOTIPO DE WHATSAPP REALISTA Y COMPACTO
  Widget _buildWhatsAppIcon() {
    return Container(
      width: 18,
      height: 18,
      decoration: const BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
      ),
      padding: const EdgeInsets.all(2),
      child: const Center(
        child: Icon(
          Icons.phone_rounded,
          size: 11,
          color: Color(0xFF25D366), 
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor, 
      appBar: AppBar(
        title: const Text("PEDIDOS WEB PENDIENTES", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        backgroundColor: isOscuro ? const Color(0xFF0D1B2A) : const Color(0xFF0D47A1),
        foregroundColor: Colors.white,
        centerTitle: true,
        elevation: 0,
      ),
      body: Stack(
        children:[
          StreamBuilder(
            stream: FirebaseFirestore.instance
                .collection('solicitudes')
                .where('adminId', isEqualTo: user?.uid)
                .snapshots(),
            builder: (context, AsyncSnapshot<QuerySnapshot> snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Center(child: CircularProgressIndicator());
              }
              if (!snapshot.hasData || snapshot.data!.docs.isEmpty) {
                return Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children:[
                      Icon(Icons.inbox_rounded, size: 80, color: Colors.grey[300]),
                      const SizedBox(height: 15),
                      Text("Bandeja vacía", style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: Colors.grey[400])),
                      const SizedBox(height: 5),
                      Text("No tienes nuevas solicitudes web", style: TextStyle(color: Colors.grey[500])),
                    ],
                  ),
                );
              }
              return ListView.builder(
                padding: const EdgeInsets.only(bottom: 20, top: 10),
                itemCount: snapshot.data!.docs.length,
                itemBuilder: (context, index) {
                  var doc = snapshot.data!.docs[index];
                  var data = doc.data() as Map<String, dynamic>;
                  List prods = data['productos'] ??[];
                  String cliente = data['cliente']['nombre'] ?? 'Sin nombre';
                  String telefono = data['cliente']['telefono'] ?? '';
                  String ciudad = data['cliente']['ciudad'] ?? '';
                  String departamento = data['cliente']['departamento'] ?? '';
                  String totalTxt = "\$${data['total']}";
                  final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
                  
                  return Card(
                    margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    elevation: 4,
                    color: isOscuro ? const Color(0xFF1E2230) : Colors.white,
                    shadowColor: isOscuro ? Colors.transparent : Colors.black12,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                      side: BorderSide(
                        color: isOscuro ? Colors.white.withOpacity(0.08) : Colors.grey.shade200,
                        width: 1.5,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Theme(
                      data: Theme.of(context).copyWith(
                        dividerColor: Colors.transparent,
                        hoverColor: Colors.transparent,
                        splashColor: Colors.transparent,
                      ),
                      child: ExpansionTile(
                        tilePadding: const EdgeInsets.all(16), // Espaciado interno cómodo
                        backgroundColor: Colors.transparent,
                        // 🔥 MODIFICACIÓN CLAVE: Quitamos leading/subtitle y diseñamos la tarjeta
                        // de forma ancha y libre dentro del título del ExpansionTile
                        title: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // NIVEL 1: CABECERA DEL CLIENTE
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(2),
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      colors: isOscuro 
                                          ? [Colors.cyanAccent, Colors.blueAccent] 
                                          : [const Color(0xFF0D47A1), Colors.blue],
                                    ),
                                  ),
                                  child: CircleAvatar(
                                    radius: 22,
                                    backgroundColor: isOscuro ? const Color(0xFF1E2230) : Colors.white,
                                    child: Icon(Icons.person_rounded, color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1), size: 24),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        cliente, 
                                        style: TextStyle(fontWeight: FontWeight.w900, fontSize: 18, color: isOscuro ? Colors.white : Colors.black87, letterSpacing: 0.3)
                                      ),
                                      const SizedBox(height: 3),
                                      Row(
                                        children: [
                                          Icon(Icons.location_on_rounded, size: 13, color: isOscuro ? Colors.white60 : Colors.grey.shade600),
                                          const SizedBox(width: 4),
                                          Expanded(
                                            child: Text(
                                              "$ciudad ${departamento.isNotEmpty ? '- $departamento' : ''}",
                                              style: TextStyle(color: isOscuro ? Colors.white60 : Colors.grey.shade600, fontSize: 12, fontWeight: FontWeight.w500),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Divider(
                                height: 1, 
                                color: isOscuro ? Colors.white.withOpacity(0.06) : Colors.grey.shade200,
                              ),
                            ),

                            // NIVEL 2: TOTAL Y EXPIRACIÓN EN EXTREMOS
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      "TOTAL PEDIDO", 
                                      style: TextStyle(
                                        fontSize: 9, 
                                        fontWeight: FontWeight.w900, 
                                        color: isOscuro ? Colors.white38 : Colors.grey.shade500,
                                        letterSpacing: 0.5
                                      )
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      totalTxt, 
                                      style: TextStyle(color: isOscuro ? Colors.greenAccent : const Color(0xFF2E7D32), fontWeight: FontWeight.w900, fontSize: 20)
                                    ),
                                  ],
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: Colors.orange.withOpacity(isOscuro ? 0.15 : 0.1),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: Colors.orange.withOpacity(0.3), width: 1)
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.access_time_filled_rounded, size: 12, color: Colors.orange),
                                      const SizedBox(width: 4),
                                      Text(
                                        _obtenerTiempoRestante(data['expireAt']),
                                        style: const TextStyle(color: Colors.orange, fontSize: 11, fontWeight: FontWeight.bold),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),

                            const SizedBox(height: 12),

                            // NIVEL 3: TELÉFONO Y WHATSAPP EN EXTREMOS
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.phone_iphone_rounded, size: 14, color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1)),
                                    const SizedBox(width: 4),
                                    Text(
                                      "+$telefono",
                                      style: TextStyle(color: isOscuro ? Colors.cyanAccent : const Color(0xFF0D47A1), fontWeight: FontWeight.bold, fontSize: 13),
                                    ),
                                  ],
                                ),
                                if (telefono.isNotEmpty)
                                  ElevatedButton.icon(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: const Color(0xFF25D366),
                                      foregroundColor: Colors.white,
                                      elevation: 2,
                                      shadowColor: const Color(0xFF25D366).withOpacity(0.3),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                      minimumSize: const Size(0, 32),
                                    ),
                                    onPressed: () => _abrirWhatsApp(telefono, data),
                                    icon: _buildWhatsAppIcon(), // 🔥 LOGOTIPO REAL
                                    label: const Text(
                                      "WhatsApp", 
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: Colors.white, letterSpacing: 0.5)
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                        children:[
                          Container(
                            decoration: BoxDecoration(
                              color: isOscuro ? Colors.black.withOpacity(0.2) : Colors.grey.shade50,
                              border: Border(
                                top: BorderSide(
                                  color: isOscuro ? Colors.white.withOpacity(0.05) : Colors.grey.shade200,
                                  width: 1
                                )
                              )
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children:[
                                Row(
                                  children: [
                                    Icon(Icons.receipt_long_rounded, size: 14, color: isOscuro ? Colors.white38 : Colors.grey),
                                    const SizedBox(width: 6),
                                    Text("ARTÍCULOS DEL PEDIDO", style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: isOscuro ? Colors.white38 : Colors.grey.shade600, letterSpacing: 0.5)),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                ...prods.map((p) {
                                  double precioOriginal = (p['precio_venta'] as num).toDouble();
                                  double descuento = (p['descuento'] ?? 0).toDouble();
                                  double precioFinal = (p['precio_final'] ?? (precioOriginal - (precioOriginal * (descuento / 100)))).toDouble();
                                  return Padding(
                                    padding: const EdgeInsets.only(bottom: 12.0),
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                          decoration: BoxDecoration(color: isOscuro ? Colors.white10 : Colors.grey[200], borderRadius: BorderRadius.circular(6)),
                                          child: Text("x${p['cantidad']}", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: isOscuro ? Colors.white : Colors.black87)),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(p['nombre'], style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: isOscuro ? Colors.white.withOpacity(0.9) : Colors.black87)),
                                              if (descuento > 0)
                                                Padding(
                                                  padding: const EdgeInsets.only(top: 2),
                                                  child: Row(
                                                    children: [
                                                      Container(
                                                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                                        decoration: BoxDecoration(color: Colors.red.withOpacity(0.15), borderRadius: BorderRadius.circular(4)),
                                                        child: Text("-$descuento%", style: TextStyle(color: isOscuro ? Colors.redAccent : Colors.red.shade700, fontSize: 10, fontWeight: FontWeight.bold)),
                                                      ),
                                                      const SizedBox(width: 6),
                                                      Text("\$${precioOriginal.toStringAsFixed(0)}", 
                                                        style: TextStyle(fontSize: 11, color: isOscuro ? const Color(0xB3FFFFFF) : Colors.grey, decoration: TextDecoration.lineThrough)),
                                                    ],
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                        Column(
                                          crossAxisAlignment: CrossAxisAlignment.end,
                                          children: [
                                            Text("\$${precioFinal.toStringAsFixed(0)}", 
                                              style: TextStyle(fontWeight: FontWeight.bold, color: descuento > 0 ? (isOscuro ? Colors.greenAccent : Colors.green.shade700) : (isOscuro ? Colors.white : Colors.black87), fontSize: 15)),
                                            Text("Subt: \$${(precioFinal * (p['cantidad'] as int)).toStringAsFixed(0)}", 
                                              style: TextStyle(fontSize: 10, color: isOscuro ? const Color(0xC7FFFFFF) : Colors.grey)),
                                          ],
                                        ),
                                      ],
                                    ),
                                  );
                                }),
                                Divider(height: 25, color: isOscuro ? Colors.white.withOpacity(0.05) : Colors.black12),
                                Row(
                                  children:[
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: isOscuro ? Colors.redAccent : Colors.red,
                                          side: BorderSide(color: isOscuro ? Colors.redAccent.withOpacity(0.5) : Colors.red),
                                          padding: const EdgeInsets.symmetric(vertical: 14),
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))
                                        ),
                                        onPressed: _procesando ? null : () => _rechazarSolicitud(doc.id),
                                        icon: const Icon(Icons.delete_outline_rounded),
                                        label: const Text("DESCARTAR", style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 0.5)),
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: isOscuro ? Colors.greenAccent.shade700 : Colors.green, 
                                          foregroundColor: Colors.white,
                                          padding: const EdgeInsets.symmetric(vertical: 14),
                                          elevation: 2,
                                          shadowColor: Colors.green.withOpacity(0.3),
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))
                                        ),
                                        onPressed: _procesando ? null : () => _procesarYAceptar(doc.id, data),
                                        icon: const Icon(Icons.check_circle_outline_rounded),
                                        label: const Text("PROCESAR", style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 0.5)),
                                      ),
                                    ),
                                  ],
                                )
                              ],
                            ),
                          )
                        ],
                      ),
                    ),
                  );
                },
              );
            },
          ),
          if (_procesando)
            Container(
              color: Colors.white.withOpacity(0.7),
              child: const Center(child: CircularProgressIndicator(color: Color(0xFF0D47A1))),
            ),
        ],
      ),
    );
  }

  void _rechazarSolicitud(String docId) async {
    if (!mounted) return;
    setState(() => _procesando = true);
    try {
      await FirebaseFirestore.instance.collection('solicitudes').doc(docId).delete();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Solicitud eliminada"), backgroundColor: Colors.red)
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Error al eliminar: $e"), backgroundColor: Colors.red)
      );
    } finally {
      if (mounted) setState(() => _procesando = false);
    }
  }

  void _procesarYAceptar(String docId, Map<String, dynamic> data) async {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    TextEditingController domCtrl = TextEditingController();
    TextEditingController descGlobalCtrl = TextEditingController();
    List prods = data['productos'] ?? [];
    Map<int, TextEditingController> descIndCtrls = {};
    for (int i = 0; i < prods.length; i++) {
      descIndCtrls[i] = TextEditingController();
    }
    bool esDescuentoGlobal = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          double domVal = double.tryParse(domCtrl.text) ?? 0;
          double pctGlobal = double.tryParse(descGlobalCtrl.text) ?? 0;
          double nuevoTotal = 0;
          return AlertDialog(
            backgroundColor: Theme.of(context).cardColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text("Ajustes del Pedido Web", 
              style: TextStyle(fontWeight: FontWeight.bold, color: isOscuro ? Colors.white : Colors.black)),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: domCtrl,
                      keyboardType: TextInputType.number,
                      onChanged: (v) => setDialogState(() {}),
                      style: TextStyle(color: isOscuro ? Colors.white : Colors.black),
                      decoration: InputDecoration(
                        labelText: "Valor Domicilio",
                        labelStyle: TextStyle(color: isOscuro ? Colors.white60 : Colors.black54),
                        prefixIcon: Icon(Icons.motorcycle, color: isOscuro ? Colors.cyanAccent : Colors.blue),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 15),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: esDescuentoGlobal 
                            ? (isOscuro ? Colors.orange.withOpacity(0.1) : Colors.orange.shade50) 
                            : (isOscuro ? Colors.white.withOpacity(0.05) : Colors.grey.shade100),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: esDescuentoGlobal ? Colors.orange : (isOscuro ? Colors.white10 : Colors.grey.shade300))
                      ),
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(esDescuentoGlobal ? "MODO: DESCUENTO GLOBAL" : "MODO: DESCUENTOS INDIVIDUALES", 
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: esDescuentoGlobal ? Colors.orange : Colors.grey)),
                        value: esDescuentoGlobal,
                        activeColor: Colors.orange,
                        onChanged: (v) => setDialogState(() => esDescuentoGlobal = v),
                      ),
                    ),
                    if (esDescuentoGlobal) ...[
                      const SizedBox(height: 15),
                      TextField(
                        controller: descGlobalCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (v) => setDialogState(() {}),
                        style: TextStyle(color: isOscuro ? Colors.white : Colors.black),
                        decoration: InputDecoration(
                          labelText: "Porcentaje Global (%)",
                          labelStyle: TextStyle(color: isOscuro ? Colors.white60 : Colors.black54),
                          suffixText: "%",
                          border: const OutlineInputBorder(),
                          prefixIcon: const Icon(Icons.percent, color: Colors.orange),
                        ),
                      ),
                    ],
                    const SizedBox(height: 15),
                    Text("DESGLOSE DE PRODUCTOS", 
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: isOscuro ? Colors.white38 : Colors.grey)),
                    const SizedBox(height: 10),
                    ...prods.asMap().entries.map((entry) {
                      int idx = entry.key;
                      var p = entry.value;
                      double pOriginal = (p['precio_venta'] as num).toDouble();
                      int cant = (p['cantidad'] as int);
                      double descBase = (p['descuento'] ?? 0).toDouble();
                      bool yaTieneDesc = descBase > 0;
                      double pctManual = (double.tryParse(descIndCtrls[idx]!.text) ?? 0);
                      double pctActual = esDescuentoGlobal ? (yaTieneDesc ? descBase : pctGlobal) : (yaTieneDesc ? descBase : pctManual);
                      double pCalculado = pOriginal - (pOriginal * (pctActual / 100));
                      nuevoTotal += (pCalculado * cant);
                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: isOscuro ? Colors.white.withOpacity(0.03) : Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: isOscuro ? Colors.white10 : Colors.grey.shade200)
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              flex: 3,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(p['nombre'], style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: isOscuro ? Colors.white : Colors.black)),
                                  const SizedBox(height: 4),
                                  Row(
                                    children: [
                                      if (pctActual > 0) ...[
                                        Text("\$${pOriginal.toStringAsFixed(0)}", 
                                          style: const TextStyle(fontSize: 11, color: Colors.red, decoration: TextDecoration.lineThrough)),
                                        const Icon(Icons.arrow_right_alt, size: 14, color: Colors.grey),
                                      ],
                                      Text("\$${pCalculado.toStringAsFixed(0)}", 
                                        style: TextStyle(fontSize: 12, color: isOscuro ? Colors.greenAccent : Colors.green, fontWeight: FontWeight.bold)),
                                      Text(" (x$cant)", style: const TextStyle(fontSize: 11, color: Colors.blueGrey)),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            if (!esDescuentoGlobal)
                              Expanded(
                                flex: 1,
                                child: yaTieneDesc 
                                  ? Column(children: [
                                      const Icon(Icons.lock, size: 14, color: Colors.orange),
                                      Text("-$descBase%", style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.orange))
                                    ])
                                  : TextField(
                                      controller: descIndCtrls[idx],
                                      keyboardType: TextInputType.number,
                                      onChanged: (v) => setDialogState(() {}),
                                      textAlign: TextAlign.center,
                                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: isOscuro ? Colors.white : Colors.black),
                                      decoration: const InputDecoration(hintText: "0%", isDense: true, border: OutlineInputBorder()),
                                    ),
                              ),
                          ],
                        ),
                      );
                    }).toList(),
                    const Divider(height: 30),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text("TOTAL FINAL:", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: isOscuro ? Colors.white70 : Colors.black)),
                        Text("\$${(nuevoTotal + domVal).toStringAsFixed(0)}", 
                          style: TextStyle(fontWeight: FontWeight.w900, color: isOscuro ? Colors.greenAccent : Colors.green, fontSize: 22)),
                      ],
                    )
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text("CANCELAR")),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: isOscuro ? Colors.cyanAccent.shade700 : const Color(0xFF0D47A1)),
                onPressed: () {
                  Map<int, double> descuentosFinales = {};
                  for (int i = 0; i < prods.length; i++) {
                    double descBase = (prods[i]['descuento'] ?? 0).toDouble();
                    if (descBase > 0) {
                      descuentosFinales[i] = descBase; 
                    } else {
                      descuentosFinales[i] = esDescuentoGlobal ? pctGlobal : (double.tryParse(descIndCtrls[i]!.text) ?? 0);
                    }
                  }
                  Navigator.pop(ctx);
                  _finalizarProcesamiento(docId, data, domVal, descuentosFinales);
                },
                child: const Text("CONTINUAR", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              )
            ],
          );
        }
      ),
    );
  }

  void _abrirWhatsApp(String telefono, Map<String, dynamic> data) async {
    String numClean = telefono.replaceAll(RegExp(r'\D'), ''); 
    if (numClean.length == 10) numClean = "57$numClean";

    String clienteNombre = data['cliente']['nombre'] ?? 'cliente';
    List prods = data['productos'] ?? [];
    String total = data['total'].toString();
    StringBuffer sb = StringBuffer();
    sb.writeln("📦 *¡Hola $clienteNombre! Recibí tu pedido de mi catálogo web*\n");
    sb.writeln("*Resumen de tu pedido:*");
    for (var p in prods) {
      double precioOriginal = (p['precio_venta'] as num).toDouble();
      double descuento = (p['descuento'] ?? 0).toDouble();
      double precioFinal = (p['precio_final'] ?? (precioOriginal - (precioOriginal * (descuento / 100)))).toDouble();
      int cant = p['cantidad'] as int;
      sb.writeln("▪️ ${cant}x ${p['nombre']} (\$${(precioFinal * cant).toStringAsFixed(0)})");
    }
    
    sb.writeln("\n*TOTAL:* \$$total");
    sb.writeln("\nTe escribo para confirmar los detalles del envío.");

    String textEncoded = Uri.encodeComponent(sb.toString());

    // Esquema nativo whatsapp:// que activa el selector de aplicaciones (WhatsApp Normal vs Business)
    Uri uriApp = numClean.length >= 10
        ? Uri.parse("whatsapp://send?phone=$numClean&text=$textEncoded")
        : Uri.parse("whatsapp://send?text=$textEncoded");

    Uri uriWeb = numClean.length >= 10
        ? Uri.parse("https://wa.me/$numClean?text=$textEncoded")
        : Uri.parse("https://api.whatsapp.com/send?text=$textEncoded");

    try {
      if (await canLaunchUrl(uriApp)) {
        await launchUrl(uriApp, mode: LaunchMode.externalApplication);
      } else if (await canLaunchUrl(uriWeb)) {
        await launchUrl(uriWeb, mode: LaunchMode.externalApplication);
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("No se pudo abrir WhatsApp en este dispositivo."))
          );
        }
      }
    } catch (e) {
      if (await canLaunchUrl(uriWeb)) {
        await launchUrl(uriWeb, mode: LaunchMode.externalApplication);
      }
    }
  }

  void _finalizarProcesamiento(String docId, Map<String, dynamic> data, double domicilio, Map<int, double> descuentosPorProd) async {
    if (!mounted) return;
    setState(() => _procesando = true); 
    try {
      List<Map<String, dynamic>> carritoAProcesar = [];
      double nuevoTotalCalculado = 0;
      List prods = data['productos'] ?? [];
      for (int i = 0; i < prods.length; i++) {
        var p = prods[i];
        double pVenta = (p['precio_venta'] as num).toDouble();
        double descFinal = descuentosPorProd[i] ?? 0;
        int cant = p['cantidad'] as int;
        double pFinal = pVenta - (pVenta * (descFinal / 100));
        nuevoTotalCalculado += pFinal * cant;
        carritoAProcesar.add({
          'id': p['id'],
          'nombre': p['nombre'],
          'precio_venta': pVenta,
          'cantidad': cant,
          'descuento': descFinal,
          'precio_final': pFinal, 
          'cart_id': p['id'].toString() + (p['o_index']?.toString() ?? ""),
          if (p['es_variante'] == true) 'es_variante': true,
          if (p['g_index'] != null) 'g_index': p['g_index'],
          if (p['o_index'] != null) 'o_index': p['o_index'],
        });
      }
      if (domicilio > 0) {
        nuevoTotalCalculado += domicilio;
        carritoAProcesar.add({
          'id': -1,
          'cart_id': 'domicilio_web',
          'nombre': 'Domicilio (Web)',
          'precio_venta': domicilio,
          'cantidad': 1,
          'es_domicilio': true,
          'descuento': 0.0,
        });
      }
      await FirebaseFirestore.instance.collection('solicitudes').doc(docId).delete();
      if (mounted) setState(() => _procesando = false);
      if (!mounted) return;
      Navigator.pushReplacement(
        context, 
        MaterialPageRoute(
          builder: (_) => PantallaRegistrarPedido(
            carrito: carritoAProcesar,
            totalPedido: nuevoTotalCalculado,
            datosPreCargados: {
              'nombre': data['cliente']['nombre'],
              'negocio': data['cliente']['negocio'],
              'direccion': data['cliente']['direccion'],
              'telefono': data['cliente']['telefono'],
              'ciudad': data['cliente']['ciudad'],
              'departamento': data['cliente']['departamento'],
            },
          )
        )
      );
    } catch (e) {
      debugPrint("Error procesando: $e");
      if (mounted) {
        setState(() => _procesando = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Error al procesar: $e"))
        );
      }
    }
  }
}

class _DialogoDescuentoCart extends StatefulWidget {
  final List<Map<String, dynamic>> carritoActual;
  final List<Map<String, dynamic>> productosOriginales;
  final bool globalInicial;
  final double pctInicial;
  final Function(List<Map<String, dynamic>>, bool, double) onAplicar;

  const _DialogoDescuentoCart({
    required this.carritoActual,
    required this.productosOriginales,
    required this.globalInicial,
    required this.pctInicial,
    required this.onAplicar,
  });

  @override
  State<_DialogoDescuentoCart> createState() => _DialogoDescuentoCartState();
}

class _DialogoDescuentoCartState extends State<_DialogoDescuentoCart> {
  late bool _globalActivo;
  bool _modoDineroGlobal = false; // false = %, true = $
  final TextEditingController _globalCtrl = TextEditingController();

  final Map<String, TextEditingController> _cantCtrls = {};
  final Map<String, TextEditingController> _valCtrls = {};
  final Map<String, bool> _modoDineroInd = {}; // false = %, true = $

  String _fmtExact(double val) {
    if (val <= 0) return "";
    if (val == val.roundToDouble()) return val.toInt().toString();
    return val
        .toStringAsFixed(4)
        .replaceAll(RegExp(r'0+$'), '')
        .replaceAll(RegExp(r'\.$'), '');
  }

  @override
  void initState() {
    super.initState();
    _globalActivo = widget.globalInicial;
    _globalCtrl.text = _fmtExact(widget.pctInicial);

    for (var item in widget.carritoActual) {
      if (item['es_domicilio'] == true) continue;

      var original = widget.productosOriginales.firstWhere(
        (p) => p['id'] == item['id'],
        orElse: () => <String, dynamic>{},
      );
      double descOriginal = original.isNotEmpty
          ? (original['descuento'] ?? 0).toDouble()
          : 0.0;
      double descAMostrar = descOriginal > 0
          ? descOriginal
          : (item['descuento'] ?? 0).toDouble();

      String id = item['cart_id']?.toString() ?? "sin_id";
      _cantCtrls[id] = TextEditingController(text: "${item['cantidad']}");
      _valCtrls[id] = TextEditingController(text: _fmtExact(descAMostrar));
      _modoDineroInd[id] = false;
    }
  }

  @override
  void dispose() {
    _globalCtrl.dispose();
    for (var c in _cantCtrls.values) c.dispose();
    for (var c in _valCtrls.values) c.dispose();
    super.dispose();
  }

  double _obtenerPctEfectivo(Map<String, dynamic> item, String id) {
    double inputVal = double.tryParse(_valCtrls[id]?.text ?? "0") ?? 0;
    if (inputVal <= 0) return 0.0;
    if (_modoDineroInd[id] == true) {
      double pVenta = (item['precio_venta'] as num).toDouble();
      return pVenta > 0 ? (inputVal / pVenta) * 100 : 0.0;
    }
    return inputVal;
  }

  bool _generaPerdida(Map<String, dynamic> item, double pctDesc) {
    double costo = (item['precio_compra'] ?? 0).toDouble();
    double ventaBase = (item['precio_venta'] ?? 0).toDouble();
    if (ventaBase <= 0) return false;
    double precioFinal = ventaBase - (ventaBase * (pctDesc / 100));
    return (precioFinal < costo);
  }

  @override
  Widget build(BuildContext context) {
    final bool isOscuro = Theme.of(context).brightness == Brightness.dark;
    bool perdidaGlobal = false;

    if (_globalActivo) {
      double rawInput = double.tryParse(_globalCtrl.text) ?? 0;
      perdidaGlobal = widget.carritoActual.any((item) {
        if (item['es_domicilio'] == true) return false;
        double pVenta = (item['precio_venta'] as num).toDouble();
        double pctG = _modoDineroGlobal
            ? (pVenta > 0 ? (rawInput / pVenta) * 100 : 0.0)
            : rawInput;
        return _generaPerdida(item, pctG);
      });
    }

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 🎨 CABECERA AZUL PRÉMIUM
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                colors: [Color(0xFF0D47A1), Color(0xFF1976D2)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.2),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.percent_rounded,
                    color: Colors.white,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "Gestión de Descuentos",
                        style: TextStyle(
                          fontWeight: FontWeight.w900,
                          fontSize: 17,
                          color: Colors.white,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        "Aplica rebajas globales o por producto",
                        style: TextStyle(color: Colors.white70, fontSize: 11),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded, color: Colors.white70),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),

          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 10),
              physics: const BouncingScrollPhysics(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 🎛️ SELECTOR MODO GLOBAL VS INDIVIDUAL
                  Container(
                    decoration: BoxDecoration(
                      color: isOscuro
                          ? Colors.white.withOpacity(0.04)
                          : Colors.grey.shade100,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: isOscuro ? Colors.white10 : Colors.grey.shade300,
                      ),
                    ),
                    child: SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      title: Text(
                        _globalActivo
                            ? "Modo: Descuento Global Activo"
                            : "Modo: Descuentos Individuales",
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w900,
                          color: _globalActivo
                              ? Colors.orange.shade800
                              : (isOscuro ? Colors.white : Colors.black87),
                        ),
                      ),
                      subtitle: const Text(
                        "Aplica a todos los artículos del carrito",
                        style: TextStyle(fontSize: 11, color: Colors.grey),
                      ),
                      value: _globalActivo,
                      activeColor: Colors.orangeAccent,
                      onChanged: (v) => setState(() => _globalActivo = v),
                    ),
                  ),

                  const SizedBox(height: 18),

                  if (_globalActivo) ...[
                    // CAMPOS DESCUENTO GLOBAL
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _globalCtrl,
                            onChanged: (v) => setState(() {}),
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            style: TextStyle(
                              color: isOscuro ? Colors.white : Colors.black,
                              fontWeight: FontWeight.bold,
                            ),
                            decoration: InputDecoration(
                              labelText: _modoDineroGlobal
                                  ? "Monto a descontar (\$)"
                                  : "Porcentaje global (%)",
                              labelStyle: TextStyle(
                                color: isOscuro
                                    ? Colors.white70
                                    : Colors.black54,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                              prefixText: _modoDineroGlobal ? "\$ " : null,
                              suffixText: !_modoDineroGlobal ? "%" : null,
                              // 🔥 BOTÓN "X" PARA LIMPIAR EL DESCUENTO GLOBAL INSTANTÁNEAMENTE
                              suffixIcon: IconButton(
                                icon: const Icon(
                                  Icons.close_rounded,
                                  size: 18,
                                  color: Colors.grey,
                                ),
                                tooltip: "Limpiar descuento global",
                                onPressed: () {
                                  setState(() {
                                    _globalCtrl.clear();
                                  });
                                },
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        ToggleButtons(
                          isSelected: [!_modoDineroGlobal, _modoDineroGlobal],
                          onPressed: (idx) =>
                              setState(() => _modoDineroGlobal = idx == 1),
                          borderRadius: BorderRadius.circular(12),
                          constraints: const BoxConstraints(
                            minWidth: 42,
                            minHeight: 48,
                          ),
                          children: const [
                            Text(
                              "%",
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                            Text(
                              "\$",
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                          ],
                        ),
                      ],
                    ),
                    if (perdidaGlobal)
                      Container(
                        margin: const EdgeInsets.only(top: 12),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.red.withOpacity(0.1),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Row(
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              color: Colors.redAccent,
                              size: 18,
                            ),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                "⚠️ Este descuento genera pérdidas en uno o más productos.",
                                style: TextStyle(
                                  color: Colors.redAccent,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),

                    const SizedBox(height: 20),
                    const Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        "VISTA PREVIA EN TIEMPO REAL:",
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: Colors.grey,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),

                    const SizedBox(height: 20),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          "VISTA PREVIA EN TIEMPO REAL:",
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: Colors.grey,
                          ),
                        ),
                        if (_modoDineroGlobal)
                          Text(
                            "Descuento prorrateado del total",
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: isOscuro
                                  ? Colors.cyanAccent
                                  : Colors.blue.shade700,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),

                    // 🔥 LISTA EN TIEMPO REAL DE PRODUCTOS CON EL DESCUENTO GLOBAL APLICADO
                    ...widget.carritoActual
                        .where((i) => i['es_domicilio'] != true)
                        .map((item) {
                          double pVenta = (item['precio_venta'] as num)
                              .toDouble();
                          int cant = (item['cantidad'] as num).toInt();
                          double subtotalItem = pVenta * cant;
                          double rawInput =
                              double.tryParse(_globalCtrl.text) ?? 0;

                          double precioFinalItem = pVenta;
                          String etiquetaDetalle = "";

                          if (_modoDineroGlobal && rawInput > 0) {
                            // Cálculo del total bruto del carrito para prorratear el monto fijo
                            double totalBrutoCarrito = widget.carritoActual
                                .where((i) => i['es_domicilio'] != true)
                                .fold(
                                  0.0,
                                  (sum, i) =>
                                      sum +
                                      ((i['precio_venta'] as num).toDouble() *
                                          (i['cantidad'] as num).toDouble()),
                                );

                            if (totalBrutoCarrito > 0) {
                              double proporcion =
                                  subtotalItem / totalBrutoCarrito;
                              double descuentoAsignadoAlItem =
                                  rawInput * proporcion;
                              double unitarioRebajado =
                                  pVenta - (descuentoAsignadoAlItem / cant);
                              precioFinalItem = unitarioRebajado < 0
                                  ? 0
                                  : unitarioRebajado;
                              etiquetaDetalle =
                                  "(- \$${descuentoAsignadoAlItem.toStringAsFixed(0)} del total)";
                            }
                          } else {
                            // Modo Porcentaje normal (%)
                            double pctG = rawInput;
                            precioFinalItem = pVenta - (pVenta * (pctG / 100));
                            if (pctG > 0)
                              etiquetaDetalle =
                                  "(-${pctG.toStringAsFixed(0)}%)";
                          }

                          return Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: isOscuro
                                  ? Colors.white.withOpacity(0.03)
                                  : Colors.grey.shade100,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: isOscuro
                                    ? Colors.white10
                                    : Colors.grey.shade300,
                              ),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item['nombre'],
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: isOscuro
                                              ? Colors.white
                                              : Colors.black87,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      if (etiquetaDetalle.isNotEmpty &&
                                          rawInput > 0)
                                        Text(
                                          etiquetaDetalle,
                                          style: TextStyle(
                                            fontSize: 10,
                                            color: isOscuro
                                                ? Colors.cyanAccent
                                                : Colors.blue.shade700,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                if (!_modoDineroGlobal && rawInput > 0) ...[
                                  Text(
                                    "\$${pVenta.toStringAsFixed(0)}",
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: Colors.grey,
                                      decoration: TextDecoration.lineThrough,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                ],
                                Text(
                                  "\$${precioFinalItem.toStringAsFixed(0)}",
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w900,
                                    color: isOscuro
                                        ? Colors.cyanAccent
                                        : const Color(0xFF0D47A1),
                                  ),
                                ),
                              ],
                            ),
                          );
                        })
                        .toList(),
                  ] else ...[
                    // LISTA DE PRODUCTOS INDIVIDUALES
                    const Text(
                      "ARTÍCULOS EN EL CARRITO",
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.grey,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 10),

                    ...widget.carritoActual.where((i) => i['es_domicilio'] != true).map((
                      item,
                    ) {
                      String id = item['cart_id']?.toString() ?? "sin_id";

                      var original = widget.productosOriginales.firstWhere(
                        (p) => p['id'] == item['id'],
                        orElse: () => <String, dynamic>{},
                      );
                      double descOriginal = original.isNotEmpty
                          ? (original['descuento'] ?? 0).toDouble()
                          : 0.0;
                      bool tieneDescInventario = descOriginal > 0;

                      double precioVenta = (item['precio_venta'] as num)
                          .toDouble();
                      double pctCalculado = tieneDescInventario
                          ? descOriginal
                          : _obtenerPctEfectivo(item, id);
                      double precioCalculado =
                          precioVenta - (precioVenta * (pctCalculado / 100));
                      bool perdidaInd = _generaPerdida(item, pctCalculado);

                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: isOscuro
                              ? Colors.white.withOpacity(0.04)
                              : Colors.grey.shade50,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: isOscuro
                                ? Colors.white10
                                : Colors.grey.shade200,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    item['nombre'],
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w900,
                                      color: isOscuro
                                          ? Colors.white
                                          : Colors.black87,
                                    ),
                                  ),
                                ),
                                Text(
                                  "\$${precioCalculado.toStringAsFixed(0)}",
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w900,
                                    color: isOscuro
                                        ? Colors.cyanAccent
                                        : const Color(0xFF0D47A1),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              "Precio base: \$${precioVenta.toStringAsFixed(0)}",
                              style: TextStyle(
                                fontSize: 11,
                                color: isOscuro ? Colors.white54 : Colors.grey,
                                decoration: pctCalculado > 0
                                    ? TextDecoration.lineThrough
                                    : null,
                              ),
                            ),
                            const SizedBox(height: 10),

                            if (tieneDescInventario)
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: Colors.orange.withOpacity(0.1),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  "🏷️ Descuento fijado desde inventario: ${_fmtExact(descOriginal)}%",
                                  style: const TextStyle(
                                    color: Colors.orangeAccent,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              )
                            else
                              Row(
                                children: [
                                  SizedBox(
                                    width: 70,
                                    child: TextField(
                                      controller: _cantCtrls[id],
                                      keyboardType: TextInputType.number,
                                      style: TextStyle(
                                        color: isOscuro
                                            ? Colors.white
                                            : Colors.black,
                                        fontWeight: FontWeight.bold,
                                      ),
                                      decoration: InputDecoration(
                                        labelText: "Cant",
                                        isDense: true,
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TextField(
                                      controller: _valCtrls[id],
                                      onChanged: (v) => setState(() {}),
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                            decimal: true,
                                          ),
                                      style: TextStyle(
                                        color: isOscuro
                                            ? Colors.white
                                            : Colors.black,
                                        fontWeight: FontWeight.bold,
                                      ),
                                      decoration: InputDecoration(
                                        labelText: _modoDineroInd[id] == true
                                            ? "Monto (\$)"
                                            : "Desc (%)",
                                        isDense: true,
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        prefixText: _modoDineroInd[id] == true
                                            ? "\$ "
                                            : null,
                                        // 🔥 BOTÓN "X" PARA QUITAR EL DESCUENTO INSTANTÁNEAMENTE
                                        suffixIcon: IconButton(
                                          icon: const Icon(
                                            Icons.close_rounded,
                                            size: 16,
                                            color: Colors.grey,
                                          ),
                                          tooltip: "Quitar descuento",
                                          onPressed: () {
                                            setState(() {
                                              _valCtrls[id]?.text = "";
                                            });
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ToggleButtons(
                                    isSelected: [
                                      !(_modoDineroInd[id] ?? false),
                                      _modoDineroInd[id] ?? false,
                                    ],
                                    onPressed: (idx) => setState(
                                      () => _modoDineroInd[id] = idx == 1,
                                    ),
                                    borderRadius: BorderRadius.circular(10),
                                    constraints: const BoxConstraints(
                                      minWidth: 36,
                                      minHeight: 38,
                                    ),
                                    children: const [
                                      Text(
                                        "%",
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      Text(
                                        "\$",
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            if (perdidaInd)
                              const Padding(
                                padding: EdgeInsets.only(top: 6),
                                child: Text(
                                  "⚠️ Este descuento genera pérdida.",
                                  style: TextStyle(
                                    color: Colors.redAccent,
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    }).toList(),
                  ],
                ],
              ),
            ),
          ),

          // 🔘 BOTÓN INFERIOR DE ACCIÓN
          Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              10,
              20,
              MediaQuery.of(context).viewInsets.bottom + 20,
            ),
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: perdidaGlobal
                    ? Colors.red
                    : (isOscuro
                          ? Colors.cyanAccent.shade700
                          : const Color(0xFF0D47A1)),
                foregroundColor: isOscuro && !perdidaGlobal
                    ? Colors.black
                    : Colors.white,
                minimumSize: const Size(double.infinity, 50),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                elevation: 3,
              ),
              onPressed: () {
                List<Map<String, dynamic>> resIndividuales = [];
                double valorGlobalFinal = 0.0;

                if (_globalActivo) {
                  double rawInput = double.tryParse(_globalCtrl.text) ?? 0;
                  if (_modoDineroGlobal) {
                    // 🔥 SI ES DINERO ($), MANDAMOS EL MONTO NEGATIVO PARA QUE LA PANTALLA PRINCIPAL SEPA QUE ES UN DESCUENTO FIJO EN EFECTIVO
                    valorGlobalFinal = -rawInput;
                  } else {
                    valorGlobalFinal = rawInput; // Porcentaje normal
                  }
                } else {
                  for (var item in widget.carritoActual) {
                    String id = item['cart_id']?.toString() ?? "sin_id";
                    if (item['es_domicilio'] == true) continue;

                    var original = widget.productosOriginales.firstWhere(
                      (p) => p['id'] == item['id'],
                      orElse: () => <String, dynamic>{},
                    );
                    double descOriginal = original.isNotEmpty
                        ? (original['descuento'] ?? 0).toDouble()
                        : 0.0;
                    if (descOriginal > 0) continue;

                    int c = int.tryParse(_cantCtrls[id]?.text ?? "0") ?? 0;
                    double pctEquivalente = _obtenerPctEfectivo(item, id);

                    if (c > 0 && pctEquivalente > 0) {
                      resIndividuales.add({
                        'cart_id': id,
                        'qty': c,
                        'desc': pctEquivalente,
                      });
                    }
                  }
                }
                widget.onAplicar(
                  resIndividuales,
                  _globalActivo,
                  valorGlobalFinal,
                );
                Navigator.pop(context);
              },
              child: Text(
                perdidaGlobal ? "GUARDAR CON PÉRDIDAS" : "APLICAR DESCUENTOS",
                style: const TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 13,
                  letterSpacing: 0.5,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LogoAnimado extends StatefulWidget {
  final ImageProvider? logoProv;
  const _LogoAnimado({this.logoProv});
  @override
  State<_LogoAnimado> createState() => _LogoAnimadoState();
}

class _LogoAnimadoState extends State<_LogoAnimado> with SingleTickerProviderStateMixin {
  late AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(seconds: 5))..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const double size = 60;
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) => Container(
        width: size + 6,
        height: size + 6,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: SweepGradient(
            transform: GradientRotation(_ctrl.value * 2 * pi),
            colors: const [
              Color(0xFF00E5FF),
              Color(0xFFFF9800),
              Color(0xFFE91E63),
              Color(0xFF00E5FF),
            ],
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.cyanAccent.withOpacity(0.3 + 0.15 * sin(_ctrl.value * 2 * pi)),
              blurRadius: 20,
              spreadRadius: 2,
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Container(
            decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFF041E42)),
            child: CircleAvatar(
              radius: size / 2,
              backgroundColor: Colors.white10,
              backgroundImage: widget.logoProv,
              child: widget.logoProv == null
                  ? const Icon(Icons.business, color: Colors.orangeAccent, size: 25)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

class AnuncioNativoWidget extends StatefulWidget {
  const AnuncioNativoWidget({super.key});

  @override
  State<AnuncioNativoWidget> createState() => _AnuncioNativoWidgetState();
}

class _AnuncioNativoWidgetState extends State<AnuncioNativoWidget> {
  BannerAd? _bannerAd;
  bool _isLoaded = false;

  final String _adUnitId = Platform.isAndroid
      ? 'ca-app-pub-2754846263403564/3464101852' // ID real Android
      : 'ca-app-pub-3940256099942544/2934735716'; // Test ID iOS

  @override
  void initState() {
    super.initState();
    _cargarAnuncio();
  }

  void _cargarAnuncio() {
    _bannerAd = BannerAd(
      adUnitId: _adUnitId,
      request: const AdRequest(),
      size: AdSize.largeBanner, 
      listener: BannerAdListener(
        onAdLoaded: (ad) {
          if (mounted) {
            setState(() {
              _isLoaded = true;
            });
          }
        },
        onAdFailedToLoad: (ad, error) {
          debugPrint('Error cargando banner seguro: ${error.message}');
          ad.dispose();
        },
      ),
    )..load();
  }

  @override
  void dispose() {
    _bannerAd?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isOscuro = Theme.of(context).brightness == Brightness.dark;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 15),
      decoration: BoxDecoration(
        color: isOscuro ? const Color(0xFF1E2230) : Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: isOscuro ? Colors.white10 : Colors.grey.shade300),
        boxShadow: [
          if (!isOscuro)
            BoxShadow(
              color: Colors.black.withOpacity(0.05),
              blurRadius: 10,
              offset: const Offset(0, 4),
            )
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 14),
            color: isOscuro ? Colors.white.withOpacity(0.05) : Colors.grey.shade50,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  "Publicidad Recomendada", 
                  style: TextStyle(
                    fontSize: 10, 
                    fontWeight: FontWeight.bold, 
                    color: isOscuro ? Colors.white54 : Colors.grey.shade600
                  ),
                ),
                Icon(Icons.info_outline, size: 12, color: isOscuro ? Colors.white54 : Colors.grey.shade400)
              ],
            ),
          ),
          
          Container(
            height: 120,
            alignment: Alignment.center,
            color: isOscuro ? Colors.black26 : Colors.grey.shade50,
            child: _isLoaded && _bannerAd != null
                ? AdWidget(ad: _bannerAd!)
                : InkWell(
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PantallaPremium())),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.stars, color: Colors.amber.shade700, size: 24),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text("¿Respaldar base de datos?", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                              Text("Sincroniza tus ventas y catálogo web al instante.", style: TextStyle(color: isOscuro ? Colors.white54 : Colors.black54, fontSize: 10)),
                            ],
                          ),
                        )
                      ],
                    ),
                  ),
          ),
          
          InkWell(
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PantallaPremium())),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 12),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: isOscuro ? Colors.white10 : Colors.black12))
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.workspace_premium, size: 16, color: Colors.orange),
                  SizedBox(width: 8),
                  Text(
                    "QUITAR ANUNCIOS (HAZTE PRO)", 
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: Colors.orange),
                  )
                ],
              ),
            ),
          )
        ],
      ),
    );
  }
}

double obtenerDescuentoVigente(dynamic descVal, dynamic fechaFinVal) {
  double desc = (descVal as num?)?.toDouble() ?? 0.0;
  if (desc <= 0) return 0.0;
  if (fechaFinVal != null && fechaFinVal.toString().trim().isNotEmpty && fechaFinVal.toString() != "null") {
    try {
      DateTime fin = DateTime.parse(fechaFinVal.toString());
      if (DateTime.now().isAfter(fin)) {
        return 0.0; // Descuento expirado
      }
    } catch (_) {}
  }
  return desc;
}

String? formatearVencimientoDescuento(
  dynamic fechaFinStr, {
  bool corto = false,
}) {
  if (fechaFinStr == null ||
      fechaFinStr.toString().trim().isEmpty ||
      fechaFinStr.toString() == "null") {
    return null;
  }
  try {
    DateTime fin = DateTime.parse(fechaFinStr.toString());
    DateTime now = DateTime.now();
    DateTime hoy = DateTime(now.year, now.month, now.day);
    DateTime finDia = DateTime(fin.year, fin.month, fin.day);

    if (now.isAfter(fin)) return null; // Descuento vencido

    const meses = [
      '',
      'Ene',
      'Feb',
      'Mar',
      'Abr',
      'May',
      'Jun',
      'Jul',
      'Ago',
      'Sep',
      'Oct',
      'Nov',
      'Dic',
    ];

    if (corto) {
      if (hoy.isAtSameMomentAs(finDia)) return "hasta hoy";
      int dias = finDia.difference(hoy).inDays;
      if (dias == 1) return "hasta mañana";
      return "hasta ${fin.day} ${meses[fin.month]}";
    } else {
      // Formato largo para el ojito (detalle completo)
      if (hoy.isAtSameMomentAs(finDia)) return "hasta hoy a las 11:59 PM";
      int dias = finDia.difference(hoy).inDays;
      if (dias == 1) return "hasta mañana a las 11:59 PM";
      return "hasta el ${fin.day} de ${meses[fin.month]} a las 11:59 PM";
    }
  } catch (_) {
    return null;
  }
}
