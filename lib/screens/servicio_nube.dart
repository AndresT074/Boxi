import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui; 
import 'servicio_fidelidad.dart';  
import 'package:path_provider/path_provider.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:sqflite/sqflite.dart';
import '../database/db_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_database/firebase_database.dart' hide Query;

class ServicioNube {
  static final FirebaseFirestore _db = FirebaseFirestore.instance;
  static final FirebaseAuth _auth = FirebaseAuth.instance;

  static DateTime? _ultimaVerifInternet;
  static bool _cacheInternet = false;

  static String? get _uid => _auth.currentUser?.uid;

  // ─────────────────────────────────────────────────────────────
  //  VALIDADOR DE ERROR DE CUOTA EXCEDIDA (RESOURCE_EXHAUSTED)
  // ─────────────────────────────────────────────────────────────
  static bool _esErrorCuota(dynamic e) {
    if (e is FirebaseException && e.code == 'resource-exhausted') {
      return true;
    }
    final msg = e.toString().toLowerCase();
    return msg.contains('resource_exhausted') ||
        msg.contains('resource-exceeded') ||
        msg.contains('quota-exceeded') ||
        msg.contains('quota exceeded');
  }

  // ─────────────────────────────────────────────────────────────
  //  INTERNET — resultado cacheado 10 segundos
  // ─────────────────────────────────────────────────────────────
  static Future<bool> tieneInternet() async {
    if (_ultimaVerifInternet != null &&
        DateTime.now().difference(_ultimaVerifInternet!).inSeconds < 10) {
      return _cacheInternet;
    }
    try {
      final r = await InternetAddress.lookup('google.com')
          .timeout(const Duration(seconds: 3));
      _cacheInternet = r.isNotEmpty && r[0].rawAddress.isNotEmpty;
    } catch (_) {
      _cacheInternet = false;
    }
    _ultimaVerifInternet = DateTime.now();
    return _cacheInternet;
  }

  // 🔥 NUEVO: Optimizador de URLs de Cloudinary integrado en el servicio de nube
  static String optimizarUrlCloudinary(String urlOriginal, {int width = 1000}) {
    if (urlOriginal.isEmpty) return urlOriginal;
    if (!urlOriginal.contains('cloudinary.com') || urlOriginal.contains('q_auto')) {
      return urlOriginal;
    }
    return urlOriginal.replaceFirst(
      '/upload/', 
      '/upload/c_limit,w_$width,q_auto,f_auto/'
    );
  }

  // 🔥 NUEVO: Compresor nativo antes de subir a Cloudinary (Ahorra 98% Storage)
  static Future<Uint8List> _comprimirImagenLocal(Uint8List bytes) async {
    final ui.Codec codec = await ui.instantiateImageCodec(bytes, targetWidth: 1024);
    final ui.FrameInfo frameInfo = await codec.getNextFrame();
    final data = await frameInfo.image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  }

  // ─────────────────────────────────────────────────────────────
  //  COLA OFFLINE
  // ─────────────────────────────────────────────────────────────
  static Future<void> _encolarOperacion({
    required String tabla,
    required String operacion,
    required String docId,
    Map<String, dynamic>? datos,
  }) async {
    try {
      final dbLocal = await DBHelper.instance.database;
      // Reemplazamos cualquier operación pendiente anterior para este doc
      await dbLocal.delete(
        'operaciones_pendientes',
        where: 'tabla = ? AND doc_id = ?',
        whereArgs: [tabla, docId],
      );
      await dbLocal.insert('operaciones_pendientes', {
        'tabla': tabla,
        'operacion': operacion,
        'doc_id': docId,
        'datos_json': datos != null ? jsonEncode(datos) : null,
        'fecha_creacion': DateTime.now().toIso8601String(),
      });
      debugPrint('📦 Encolado offline: $operacion $tabla/$docId');
    } catch (e) {
      debugPrint('Error encolando operación: $e');
    }
  }

  static Future<void> procesarColaOffline() async {
    if (_uid == null) return;
    if (!await tieneInternet()) return;
    // Limpieza de cola acumulada antigua para evitar sobreescrituras desfasadas
    try {
      final dbLocal = await DBHelper.instance.database;
      final pendientes = await dbLocal.query('operaciones_pendientes');
      if (pendientes.isNotEmpty) {
        await respaldarDatosPrivadosRTDB();
        await compilarYSubirCatalogoRTDB();
        await dbLocal.delete('operaciones_pendientes');
        debugPrint('🧹 Cola offline procesada y sincronizada directamente con RTDB.');
        return;
      }
    } catch (e) {
      debugPrint('Error limpiando cola offline: $e');
    }
    try {
      final dbLocal = await DBHelper.instance.database;
      final pendientes = await dbLocal.query(
        'operaciones_pendientes',
        orderBy: 'fecha_creacion ASC',
      );
      if (pendientes.isEmpty) return;

      debugPrint('🔄 Procesando ${pendientes.length} operaciones pendientes...');

      final prefs = await SharedPreferences.getInstance();
      bool esPremium = prefs.getBool('es_premium') ?? false;

      // 📸 INTERCEPTOR DE CLOUDINARY PARA FOTOS CREADAS OFFLINE
      if (esPremium) {
        for (final op in pendientes) {
          final String tabla = op['tabla'] as String;
          if (op['operacion'] != 'delete' && tabla == 'productos') {
            final String jsonString = op['datos_json'] as String;
            final Map<String, dynamic> datos = Map<String, dynamic>.from(jsonDecode(jsonString));

            // 1. Subir foto principal de producto a Cloudinary
            String foto = datos['foto_path']?.toString() ?? "";
            if (foto.isNotEmpty && !foto.startsWith('http')) {
               String url = await subirImagenACloudinary(foto);
               if (url.isNotEmpty) {
                 datos['foto_path'] = url;
                 await dbLocal.update('productos', {'foto_path': url}, where: 'id = ?', whereArgs: [datos['id']]);
               }
            }
            
            // 2. Subir fotos de variantes a Cloudinary
            String varStr = datos['variantes']?.toString() ?? "";
            if (varStr.length > 5) {
               bool varCambiada = false;
               List<dynamic> dec = jsonDecode(varStr);
               var grupos = (dec.isNotEmpty && !dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
               for (var g in grupos) {
                 for (var o in g['opciones']) {
                   String vFoto = o['foto_path']?.toString() ?? "";
                   if (vFoto.isNotEmpty && !vFoto.startsWith('http')) {
                      String vUrl = await subirImagenACloudinary(vFoto);
                      if (vUrl.isNotEmpty) {
                        o['foto_path'] = vUrl;
                        varCambiada = true;
                      }
                   }
                 }
               }
               if (varCambiada) {
                 await dbLocal.update('productos', {'variantes': jsonEncode(dec)}, where: 'id = ?', whereArgs: [datos['id']]);
               }
            }
          }
        }
      }

      // 🚀 Sincronizar datos privados y catálogo compilado a Realtime DB
      await respaldarDatosPrivadosRTDB().timeout(const Duration(seconds: 5));
      await compilarYSubirCatalogoRTDB().timeout(const Duration(seconds: 5));

      await dbLocal.delete('operaciones_pendientes');

      try {
        final uid = _auth.currentUser?.uid;
        if (uid != null) {
          DatabaseReference ref = FirebaseDatabase.instance.ref("sync_triggers/$uid");
          await ref.update({
            'sync': ServerValue.timestamp,
            'productos': ServerValue.timestamp,
            'catalogos_web': ServerValue.timestamp,
          });
        }
      } catch (_) {}

      debugPrint('✅ Cola offline procesada: fotos subidas a Cloudinary y sincronizado a Realtime DB.');
    } catch (e) {
      debugPrint('Error en procesarColaOffline: $e');
    }
  }

  // ─────────────────────────────────────────────────────────────
  //  ESCRITURA CON FALLBACK AUTOMÁTICO A REALTIME / OFFLINE
  // ─────────────────────────────────────────────────────────────
  static Future<void> _escribir({
    required String tabla,
    required String docId,
    required Map<String, dynamic> datos,
  }) async {
    final uidActual = _auth.currentUser?.uid;
    if (uidActual == null) return;

    final Map<String, dynamic> datosLimpios = Map.from(datos)
      ..remove('archivado')
      ..remove('ultima_modificacion')
      ..remove('eliminado');

    bool hayRed = await tieneInternet();

    if (hayRed) {
      try {
        // 🔥 Timeout de 3 segundos: si la red falla o está lenta, pasa al catch y ENCOLA OFFLINE
        await Future.wait([
          respaldarDatosPrivadosRTDB(),
          if (tabla == 'productos' || tabla == 'categorias') compilarYSubirCatalogoRTDB(),
        ]).timeout(const Duration(seconds: 3));

        try {
          DatabaseReference ref = FirebaseDatabase.instance.ref("sync_triggers/$uidActual");
          await ref.update({tabla: ServerValue.timestamp}).timeout(const Duration(seconds: 2));
        } catch (_) {}

        final dbLocal = await DBHelper.instance.database;
        await dbLocal.delete(
          'operaciones_pendientes',
          where: 'tabla = ? AND doc_id = ?',
          whereArgs: [tabla, docId],
        );
      } catch (e) {
        debugPrint('⏱️ Timeout o fallo de red en RTDB ($tabla/$docId) — Encolando OFFLINE de inmediato...');
        await _encolarOperacion(
          tabla: tabla,
          operacion: 'set',
          docId: docId,
          datos: datosLimpios,
        );
      }
    } else {
      // Offline detectado: guardar en la cola de operaciones pendientes directamente
      await _encolarOperacion(
        tabla: tabla,
        operacion: 'set',
        docId: docId,
        datos: datosLimpios,
      );
    }
  }
  
  // ─────────────────────────────────────────────────────────────
  //  ELIMINACIÓN CON FALLBACK AUTOMÁTICO A REALTIME / OFFLINE
  // ─────────────────────────────────────────────────────────────
  static Future<void> _eliminar({
    required String tabla,
    required String docId,
  }) async {
    if (_uid == null) return;

    if (await tieneInternet()) {
      try {
        await respaldarDatosPrivadosRTDB();
        if (tabla == 'productos' || tabla == 'categorias') {
          await compilarYSubirCatalogoRTDB();
        }

        try {
          DatabaseReference ref = FirebaseDatabase.instance.ref("sync_triggers/$_uid");
          await ref.update({tabla: ServerValue.timestamp});
        } catch (_) {}

        final dbLocal = await DBHelper.instance.database;
        await dbLocal.delete(
          'operaciones_pendientes',
          where: 'tabla = ? AND doc_id = ?',
          whereArgs: [tabla, docId],
        );
      } catch (e) {
        debugPrint('Error eliminando en RTDB ($tabla/$docId): $e — encolando...');
        await _encolarOperacion(
          tabla: tabla,
          operacion: 'delete',
          docId: docId,
        );
      }
    } else {
      await _encolarOperacion(
        tabla: tabla,
        operacion: 'delete',
        docId: docId,
      );
    }
  }

  static Future<void> eliminarProductoNube(int id) async {
    try {
      final dbLocal = await DBHelper.instance.database;
      await dbLocal.delete('productos', where: 'id = ?', whereArgs: [id]);
      await dbLocal.delete('fotos_variantes', where: 'producto_id = ?', whereArgs: [id]);
    } catch (e) {
      debugPrint("Error borrando producto localmente: $e");
    }
    await _eliminar(tabla: 'productos', docId: id.toString());
    await compilarYSubirCatalogoRTDB();
  }
  // ─────────────────────────────────────────────────────────────
  //  DESCARGA CON CHUNKING Y BARRERA ANTI-CUOTA (FALLBACK A RTDB)
  // ─────────────────────────────────────────────────────────────
  static Future<bool> descargarSoloModificados(
    String uid, String tabla, String campoFecha) async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('es_premium') ?? false)) return false;
    if (!await tieneInternet()) return false;

    try {
      final dbLocal = await DBHelper.instance.database;
      String pathBoxi = prefs.getString('local_boxi_path') ?? "/storage/emulated/0/Pictures/Boxi";

      final res = await dbLocal
          .rawQuery('SELECT MAX($campoFecha) as ultima FROM $tabla');
      final String? ultimaFechaLocal = res.first['ultima']?.toString();
      debugPrint('🔍 $tabla → ultima fecha local: "$ultimaFechaLocal"');

      Query query = _db.collection('usuarios').doc(uid).collection(tabla);

      if (ultimaFechaLocal != null && ultimaFechaLocal.isNotEmpty) {
        final DateTime? dt = DateTime.tryParse(ultimaFechaLocal);
        if (dt != null) {
          query = query.where(
            'ultima_modificacion',
            isGreaterThan: Timestamp.fromDate(dt.toUtc()),
          );
        }
      }

      final snapshot = await query.get();
      debugPrint('🔍 $tabla → docs en Firestore: ${snapshot.docs.length}');
      if (snapshot.docs.isEmpty) return false;

      final List<Map<String, dynamic>> columnasSQLite =
          await dbLocal.rawQuery('PRAGMA table_info($tabla)');
      final Set<String> columnasValidas =
          columnasSQLite.map((c) => c['name'] as String).toSet();
      debugPrint('🔍 $tabla → columnas SQLite: $columnasValidas');

      // 🔥 SALVAVIDAS ANTI-COLAPSO DE MEMORIA EN SQLITE (CHUNKING)
      int chunkSize = 10; // Guardar de 10 en 10
      for (int i = 0; i < snapshot.docs.length; i += chunkSize) {
        int fin = (i + chunkSize < snapshot.docs.length) ? i + chunkSize : snapshot.docs.length;
        List<QueryDocumentSnapshot> chunk = snapshot.docs.sublist(i, fin);

        final Batch batch = dbLocal.batch();
        for (final doc in chunk) {
          final Map<String, dynamic> raw =
              Map<String, dynamic>.from(doc.data() as Map<String, dynamic>);

          final Map<String, dynamic> mapLocal = {};
          raw.forEach((key, value) {
            if (!columnasValidas.contains(key)) return;

            if (value is Timestamp) {
              mapLocal[key] = value.toDate().toIso8601String();
            } else if (value is List && value.isNotEmpty && value[0] is int) {
              mapLocal[key] = Uint8List.fromList(List<int>.from(value));
            } else if (value is Blob) {
              mapLocal[key] = value.bytes;
            } else if (value is List || value is Map) {
              // Ignorar
            } else {
              mapLocal[key] = value;
            }
          });
          if (tabla == 'pedidos') {
            mapLocal['fecha_hora'] ??= '2000-01-01 00:00:00';
            mapLocal['cliente_id'] ??= 0;
            mapLocal['vendedor_id'] ??= 0;
            mapLocal['total_venta'] ??= 0.0;
            mapLocal['ganancia_total'] ??= 0.0;
            mapLocal['estado'] ??= 'Desconocido';
          }
          batch.insert(tabla, mapLocal,
              conflictAlgorithm: ConflictAlgorithm.replace);

          if (tabla == 'productos') {
            String mainFoto = mapLocal['foto_path']?.toString() ?? "";
            if (mainFoto.isNotEmpty && mainFoto.startsWith('http')) {
              descargarFotoIndividualEnSegundoPlano(mainFoto, pathBoxi);
            }

            String varStr = mapLocal['variantes']?.toString() ?? "";
            if (varStr.length > 5) {
              try {
                List<dynamic> dec = jsonDecode(varStr);
                var grupos = (dec.isNotEmpty && !dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
                for (var g in grupos) {
                  for (var o in g['opciones']) {
                    String varFoto = o['foto_path']?.toString() ?? "";
                    if (varFoto.isNotEmpty && varFoto.startsWith('http')) {
                      descargarFotoIndividualEnSegundoPlano(varFoto, "$pathBoxi/Variantes");
                    }
                  }
                }
              } catch (_) {}
            }
          }
        }
        // Guardamos y liberamos memoria
        await batch.commit(noResult: true);
      }
      
      debugPrint('✅ Descargados ${snapshot.docs.length} docs de $tabla');
      return true;
    } catch (e, stack) {
      if (_esErrorCuota(e)) {
        debugPrint('🚨 CUOTA FIRESTORE EXCEDIDA EN LECTURA ($tabla). Descargando desde Realtime DB...');
        await importarCatalogoDesdeRTDB(uid);
        await descargarDatosPrivadosRTDB();
        return true;
      }
      debugPrint('❌ Error descargarSoloModificados ($tabla): $e');
      debugPrint('$stack');
      return false;
    }
  }

  static List<dynamic> _extraerLista(dynamic obj) {
    if (obj == null) return [];
    if (obj is List) return obj;
    if (obj is Map) {
      var keys = obj.keys.toList();
      try {
        keys.sort(
          (a, b) => int.parse(a.toString()).compareTo(int.parse(b.toString())),
        );
      } catch (_) {}
      return keys.map((k) => obj[k]).toList();
    }
    return [];
  }

  static Map<String, dynamic> _extraerMapa(dynamic obj) {
    if (obj == null || obj is! Map) return {};
    Map<String, dynamic> res = {};
    obj.forEach((k, v) {
      res[k.toString()] = v;
    });
    return res;
  }

  static Future<void> descargarDatosPrivadosRTDB() async {
    if (_uid == null || !await tieneInternet()) return;
    try {
      final ref = FirebaseDatabase.instance.ref("datos_privados/$_uid");
      final snap = await ref.get();
      if (!snap.exists) return;

      final rawValue = snap.value;
      Map<String, dynamic> datos = {};

      if (rawValue != null) {
        if (rawValue is String) {
          try {
            final decoded = jsonDecode(rawValue);
            if (decoded is Map) datos = _extraerMapa(decoded);
          } catch (_) {}
        } else if (rawValue is Map) {
          datos = _extraerMapa(rawValue);
        }
      }

      if (datos.isEmpty) return;

      final dbLocal = await DBHelper.instance.database;

      // 🛡️ CREA AUTOMÁTICAMENTE LAS COLUMNAS FALTANTES SI NO EXISTEN
      Future<void> asegurarColumna(
        String tabla,
        String columna,
        String tipoDef,
      ) async {
        try {
          final cols = await dbLocal.rawQuery("PRAGMA table_info($tabla);");
          bool existe = cols.any(
            (c) => c['name'].toString().toLowerCase() == columna.toLowerCase(),
          );
          if (!existe) {
            await dbLocal.execute(
              "ALTER TABLE $tabla ADD COLUMN $columna $tipoDef;",
            );
          }
        } catch (_) {}
      }

      await asegurarColumna('productos', 'stock_minimo', 'INTEGER DEFAULT 0');
      await asegurarColumna('ajustes_capital', 'cantidad', 'INTEGER DEFAULT 0');
      await asegurarColumna('ajustes_capital', 'proveedor_id', 'INTEGER');
      await asegurarColumna('puntos_clientes', 'client_uid', 'TEXT');

      final Batch batch = dbLocal.batch();
      final WriteBatch batchFirestore = _db.batch();
      bool huboBorradosFirestore = false;

      const tablasPrivadas = [
        'vendedores',
        'proveedores',
        'clientes',
        'pedidos',
        'detalle_pedidos',
        'reportes_guardados',
        'ajustes_capital',
      ];

      for (String t in tablasPrivadas) {
        if (datos[t] != null) {
          final lista = _extraerLista(datos[t]);
          Set<int> idsNube = {};

          // 🛡️ Obtiene las columnas reales de SQLite para filtrar cualquier campo desconocido
          final List<Map<String, dynamic>> columnasTabla = await dbLocal
              .rawQuery('PRAGMA table_info($t)');
          final Set<String> columnasValidas = columnasTabla
              .map((c) => c['name'].toString())
              .toSet();

          for (var item in lista) {
            if (item == null || item is! Map) continue;
            Map<String, dynamic> mapBruto = _extraerMapa(item);

            if (mapBruto['id'] != null) {
              idsNube.add((mapBruto['id'] as num).toInt());
            }

            if (t == 'pedidos') {
              if (mapBruto['estado'] == null ||
                  mapBruto['estado'].toString().trim().isEmpty) {
                mapBruto['estado'] = 'Pendiente';
              }
            }

            if (t == 'pedidos' && mapBruto['firma'] != null) {
              if (mapBruto['firma'] is String) {
                try {
                  mapBruto['firma'] = base64Decode(mapBruto['firma']);
                } catch (_) {}
              } else if (mapBruto['firma'] is List) {
                mapBruto['firma'] = Uint8List.fromList(
                  List<int>.from(mapBruto['firma']),
                );
              }
            }

            // 🛡️ Solo incluye en la inserción las columnas que SQLite reconoce
            Map<String, dynamic> mapLocal = {};
            mapBruto.forEach((key, val) {
              if (columnasValidas.contains(key)) {
                mapLocal[key] = val;
              }
            });

            batch.insert(
              t,
              mapLocal,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          // 🧹 BORRADO SINCRO: Si borraste en Realtime DB, se elimina en SQLite Y TAMBIÉN en Firestore
          if (idsNube.isNotEmpty) {
            final regLocales = await dbLocal.query(t, columns: ['id']);
            for (var row in regLocales) {
              int idLoc = row['id'] as int;
              if (!idsNube.contains(idLoc) && idLoc != -1) {
                batch.delete(t, where: 'id = ?', whereArgs: [idLoc]);

                DocumentReference docRef = _db
                    .collection('usuarios')
                    .doc(_uid)
                    .collection(t)
                    .doc(idLoc.toString());
                batchFirestore.delete(docRef);
                huboBorradosFirestore = true;
              }
            }
          }
        }
      }

      await batch.commit(noResult: true);

      if (huboBorradosFirestore) {
        try {
          await batchFirestore.commit();
        } catch (_) {}
      }

      final prefs = await SharedPreferences.getInstance();
      if (datos['timestamp_privado'] != null) {
        int ts = (datos['timestamp_privado'] as num).toInt();
        await prefs.setInt('rt_timestamp_privado_$_uid', ts);
      }
      debugPrint("✅ Datos privados sincronizados en SQLite.");
    } catch (e) {
      debugPrint("Error bajando datos privados de RTDB: $e");
    }
  }

  static DateTime? _ultimoBorradosCheck;

  static Future<void> sincronizarBorradosFisicos(
    String uid,
    String tabla, {
    bool force = false,
  }) async {
    if (!await tieneInternet()) return;

    // 💡 Evita ráfagas repetidas en menos de 5 segundos
    if (!force &&
        _ultimoBorradosCheck != null &&
        DateTime.now().difference(_ultimoBorradosCheck!).inSeconds < 5) {
      return;
    }
    _ultimoBorradosCheck = DateTime.now();

    try {
      final dbLocal = await DBHelper.instance.database;
      List<int> idsNube = [];
      bool consultaExitosa = false;

      // Auxiliar para convertir Lists o Maps de RTDB en una lista limpia
      List<dynamic> extraerLista(dynamic obj) {
        if (obj == null) return [];
        if (obj is List) return obj;
        if (obj is Map) return obj.values.toList(); // 🔥 Permite leer Maps cuando RTDB convierte arrays
        return [];
      }

      if (tabla == 'productos' || tabla == 'categorias') {
        final ref = FirebaseDatabase.instance.ref("catalogos_web/$uid");
        final snap = await ref.get();
        if (snap.exists && snap.value != null) {
          consultaExitosa = true;
          Map<String, dynamic> datos = {};
          final rawValue = snap.value;

          if (rawValue is String) {
            try { datos = jsonDecode(rawValue); } catch (_) {}
          } else if (rawValue is Map) {
            rawValue.forEach((k, v) => datos[k.toString()] = v);
          }

          if (tabla == 'productos') {
            final activos = extraerLista(datos['productos']);
            final inactivos = extraerLista(datos['productos_inactivos']);
            for (var p in [...activos, ...inactivos]) {
              if (p != null && p is Map && p['id'] != null) {
                idsNube.add((p['id'] as num).toInt());
              }
            }
          } else if (tabla == 'categorias') {
            final activos = extraerLista(datos['categorias']);
            final inactivos = extraerLista(datos['categorias_inactivas']);
            for (var c in [...activos, ...inactivos]) {
              if (c != null && c is Map && c['id'] != null) {
                idsNube.add((c['id'] as num).toInt());
              }
            }
          }
        }
      } else {
        // Sincronización de borrados desde Realtime DB para tablas privadas
        final ref = FirebaseDatabase.instance.ref("datos_privados/$uid/$tabla");
        final snap = await ref.get();
        if (snap.exists && snap.value != null) {
          consultaExitosa = true;
          final raw = snap.value;
          List<dynamic> lista = extraerLista(raw);
          for (var item in lista) {
            if (item != null && item is Map && item['id'] != null) {
              idsNube.add((item['id'] as num).toInt());
            }
          }
        }
      }

      if (!consultaExitosa || idsNube.isEmpty) {
        // 🛑 ESCUDO ACTIVO: Si la nube no devolvió IDs, NUNCA borrar la base de datos local
        return;
      }

      final registrosLocales = await dbLocal.query(tabla, columns: ['id']);
      final List<int> idsLocales = registrosLocales.map((row) => row['id'] as int).toList();

      final Batch batchLocal = dbLocal.batch();
      bool huboBorrados = false;

      for (int idLocal in idsLocales) {
        if (!idsNube.contains(idLocal) && idLocal != -1) {
          batchLocal.delete(tabla, where: 'id = ?', whereArgs: [idLocal]);
          if (tabla == 'productos') {
            batchLocal.delete('fotos_variantes', where: 'producto_id = ?', whereArgs: [idLocal]);
          }
          huboBorrados = true;
        }
      }

      if (huboBorrados) {
        await batchLocal.commit(noResult: true);
        debugPrint("🧹 Borrados de la consola web sincronizados y eliminados de SQLite ($tabla).");
      }
    } catch (e) {
      debugPrint('Error sincronizarBorradosFisicos ($tabla): $e');
    }
  }

  static Future<bool> sincronizarBorradoYOrden(
      String uid, String tabla) async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('es_premium') ?? false)) return false;
    if (!await tieneInternet()) return false;

    try {
      final dbLocal = await DBHelper.instance.database;

      final snapshot = await _db
          .collection('usuarios')
          .doc(uid)
          .collection(tabla)
          .get();

      final registrosLocales =
          await dbLocal.query(tabla, columns: ['id']);
      List<int> idsNube = snapshot.docs
          .map((doc) => int.tryParse(doc.id) ?? -1)
          .toList();
      List<int> idsLocales =
          registrosLocales.map((row) => row['id'] as int).toList();

      final Batch batch = dbLocal.batch();

      for (int idLocal in idsLocales) {
        if (!idsNube.contains(idLocal)) {
          batch.delete(tabla, where: 'id = ?', whereArgs: [idLocal]);
        }
      }

      for (final doc in snapshot.docs) {
        final map = doc.data();
        if (map.containsKey('orden') && map.containsKey('id')) {
          batch.update(tabla, {'orden': map['orden']},
              where: 'id = ?', whereArgs: [map['id']]);
        }
      }

      await batch.commit(noResult: true);
      await descargarSoloModificados(uid, tabla, 'ultima_modificacion');
      return true;
    } catch (e) {
      if (_esErrorCuota(e)) {
        debugPrint('🚨 CUOTA FIRESTORE EXCEDIDA en sincronizarBorradoYOrden ($tabla). Fallback a RTDB.');
        await importarCatalogoDesdeRTDB(uid);
      } else {
        debugPrint('Error sincronizarBorradoYOrden ($tabla): $e');
      }
      return false;
    }
  }

  // 🔥 NUEVO: Forzar descarga completa ignorando fechas (rescata inactivos/perdidos)
  static Future<bool> descargarTablaCompleta(String uid, String tabla) async {
    if (!await tieneInternet()) return false;
    try {
      final dbLocal = await DBHelper.instance.database;
      final snapshot = await _db.collection('usuarios').doc(uid).collection(tabla).get();
      if (snapshot.docs.isEmpty) return false;

      final List<Map<String, dynamic>> columnasSQLite = await dbLocal.rawQuery('PRAGMA table_info($tabla)');
      final Set<String> columnasValidas = columnasSQLite.map((c) => c['name'] as String).toSet();

      int chunkSize = 20; 
      for (int i = 0; i < snapshot.docs.length; i += chunkSize) {
        int fin = (i + chunkSize < snapshot.docs.length) ? i + chunkSize : snapshot.docs.length;
        List<QueryDocumentSnapshot> chunk = snapshot.docs.sublist(i, fin);
        
        final Batch batch = dbLocal.batch();
        for (final doc in chunk) {
          final Map<String, dynamic> raw = Map<String, dynamic>.from(doc.data() as Map<String, dynamic>);
          final Map<String, dynamic> mapLocal = {};
          
          raw.forEach((key, value) {
            if (!columnasValidas.contains(key)) return;
            if (value is Timestamp) {
              mapLocal[key] = value.toDate().toIso8601String();
            } else if (value is Blob) {
              mapLocal[key] = value.bytes;
            } else if (value is List || value is Map) {
              mapLocal[key] = jsonEncode(value);
            } else {
              mapLocal[key] = value;
            }
          });
          batch.insert(tabla, mapLocal, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      }
      return true;
    } catch (e) {
      if (_esErrorCuota(e)) {
        debugPrint('🚨 CUOTA FIRESTORE EXCEDIDA en descargarTablaCompleta ($tabla). Fallback a RTDB.');
        await importarCatalogoDesdeRTDB(uid);
      } else {
        debugPrint('❌ Error descargarTablaCompleta ($tabla): $e');
      }
      return false;
    }
  }

  // 🔥 NUEVO: Función para rescatar datos que no se subieron al JSON en su momento
  static Future<void> rescatarDatosPerdidosFirestore(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    bool yaRescatado = prefs.getBool('rescate_inactivos_v1_$uid') ?? false;
    if (yaRescatado) return;

    if (!await tieneInternet()) return;

    try {
      debugPrint('🚀 INICIANDO RESCATE DE FIRESTORE (Inactivos perdidos)');
      await descargarTablaCompleta(uid, 'categorias');
      await descargarTablaCompleta(uid, 'productos');
      
      // Recompilar RTDB con el JSON completo (ahora sí subirá los inactivos)
      await compilarYSubirCatalogoRTDB();
      
      await prefs.setBool('rescate_inactivos_v1_$uid', true);
      debugPrint('✅ RESCATE COMPLETADO CON ÉXITO');
    } catch (e) {
      debugPrint('❌ ERROR EN RESCATE: $e');
    }
  }

  static Future<void> descargarTodoDesdeNube() async {
    if (_uid == null) return;
    await importarCatalogoDesdeRTDB(_uid!);
    await descargarDatosPrivadosRTDB();
    List<Future<bool>> descargas = [];
    const List<String> tablasPrivadas = [
      'vendedores',
      'clientes',
      'pedidos',
      'detalle_pedidos',
      'reportes_guardados',
      'ajustes_capital',
      'tarjetas_fidelidad',
      'puntos_clientes',
    ];
    
    for (final t in tablasPrivadas) {
      descargas.add(descargarSoloModificados(_uid!, t, 'ultima_modificacion'));
    }
    await Future.wait(descargas);

    // 🚀 Si hay inventario local SQLite, asegurar que esté subido en Realtime DB
    await sincronizarCatalogoLocalSiExiste();
  }

  static Future<void> importarCatalogoDesdeRTDB(String uid) async {
    try {
      if (!await tieneInternet()) return;
      final ref = FirebaseDatabase.instance.ref("catalogos_web/$uid");
      final snap = await ref.get();
      if (!snap.exists) return;

      final dbLocal = await DBHelper.instance.database;

      // 🛡️ Asegura la columna antes de insertar productos
      try {
        final cols = await dbLocal.rawQuery("PRAGMA table_info(productos);");
        bool existe = cols.any(
          (c) => c['name'].toString().toLowerCase() == 'stock_minimo',
        );
        if (!existe) {
          await dbLocal.execute(
            "ALTER TABLE productos ADD COLUMN stock_minimo INTEGER DEFAULT 0;",
          );
        }
      } catch (_) {}
      Map<String, dynamic> datos = {};
      final rawValue = snap.value;
      if (rawValue is String) {
        try {
          datos = _extraerMapa(jsonDecode(rawValue));
        } catch (_) {}
      } else if (rawValue is Map) {
        datos = _extraerMapa(rawValue);
      }

      final prefs = await SharedPreferences.getInstance();
      String pathBoxi =
          prefs.getString('local_boxi_path') ??
          "/storage/emulated/0/Pictures/Boxi";

      // 1. Restaurar perfil comercial en SharedPreferences
      if (datos['negocio'] != null && datos['negocio'] is Map) {
        final neg = _extraerMapa(datos['negocio']);
        if (neg['nombre_negocio'] != null)
          await prefs.setString(
            'nombre_negocio',
            neg['nombre_negocio'].toString(),
          );
        if (neg['logo_base64'] != null)
          await prefs.setString('logo_path', neg['logo_base64'].toString());
        if (neg['whatsapp_admin'] != null)
          await prefs.setString(
            'whatsapp_admin',
            neg['whatsapp_admin'].toString(),
          );
      }

      final Batch batch = dbLocal.batch();

      // 🛡️ Leer columnas válidas de SQLite para filtrar cualquier campo incompatible
      final List<Map<String, dynamic>> colsCatInfo = await dbLocal.rawQuery(
        'PRAGMA table_info(categorias)',
      );
      final Set<String> colsCats = colsCatInfo
          .map((c) => c['name'].toString())
          .toSet();

      final List<Map<String, dynamic>> colsProdInfo = await dbLocal.rawQuery(
        'PRAGMA table_info(productos)',
      );
      final Set<String> colsProds = colsProdInfo
          .map((c) => c['name'].toString())
          .toSet();

      // 2. Encolar Categorías Activas e Inactivas
      if (datos['categorias'] != null) {
        final cats = _extraerLista(datos['categorias']);
        for (var c in cats) {
          if (c != null && c is Map) {
            Map<String, dynamic> catLimpia = {};
            _extraerMapa(c).forEach((k, v) {
              if (colsCats.contains(k)) catLimpia[k] = v;
            });
            batch.insert(
              'categorias',
              catLimpia,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }
      }

      if (datos['categorias_inactivas'] != null) {
        final catsInactivas = _extraerLista(datos['categorias_inactivas']);
        for (var c in catsInactivas) {
          if (c != null && c is Map) {
            Map<String, dynamic> catLimpia = {};
            _extraerMapa(c).forEach((k, v) {
              if (colsCats.contains(k)) catLimpia[k] = v;
            });
            batch.insert(
              'categorias',
              catLimpia,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }
      }

      // 3. Evitar resucitar productos borrados offline
      final pendientesEliminar = await dbLocal.query(
        'operaciones_pendientes',
        columns: ['doc_id'],
        where: "tabla = 'productos' AND operacion = 'delete'",
      );
      final Set<String> idsEliminadosOffline = pendientesEliminar
          .map((e) => e['doc_id'].toString())
          .toSet();

      // 3b. Encolar y Descargar Productos Activos
      if (datos['productos'] != null) {
        final prods = _extraerLista(datos['productos']);
        for (var p in prods) {
          if (p != null &&
              p is Map &&
              !idsEliminadosOffline.contains(p['id']?.toString())) {
            final Map<String, dynamic> mapBruto = _extraerMapa(p);
            if (mapBruto['variantes'] != null &&
                mapBruto['variantes'] is! String) {
              mapBruto['variantes'] = jsonEncode(mapBruto['variantes']);
            }

            Map<String, dynamic> mapLimpio = {};
            mapBruto.forEach((k, v) {
              if (colsProds.contains(k)) mapLimpio[k] = v;
            });

            // 🛡️ Si la nube trae precio 0 o nulo pero en el celular ya había un precio real, NO sobreescribir con 0
            int prodId = (mapLimpio['id'] as num?)?.toInt() ?? -1;
            if (prodId != -1) {
              final prodExistente = await dbLocal.query(
                'productos',
                columns: ['precio_compra', 'proveedor_id'],
                where: 'id = ?',
                whereArgs: [prodId],
              );
              if (prodExistente.isNotEmpty) {
                double pcExistente =
                    (prodExistente.first['precio_compra'] as num?)
                        ?.toDouble() ??
                    0.0;
                double pcNube =
                    (mapLimpio['precio_compra'] as num?)?.toDouble() ?? 0.0;
                if (pcExistente > 0 && pcNube <= 0) {
                  mapLimpio['precio_compra'] = pcExistente;
                }
                if (prodExistente.first['proveedor_id'] != null &&
                    mapLimpio['proveedor_id'] == null) {
                  mapLimpio['proveedor_id'] =
                      prodExistente.first['proveedor_id'];
                }
              }
            }
            mapLimpio['precio_compra'] ??= 0;

            batch.insert(
              'productos',
              mapLimpio,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );

            String mainFoto = mapBruto['foto_path']?.toString() ?? "";
            if (mainFoto.isNotEmpty && mainFoto.startsWith('http')) {
              encolarDescargaFoto(mainFoto, pathBoxi);
            }

            if (mapBruto['variantes'] != null) {
              try {
                List<dynamic> dec = mapBruto['variantes'] is String
                    ? jsonDecode(mapBruto['variantes'])
                    : mapBruto['variantes'];
                var grupos = (dec.isNotEmpty && !dec[0].containsKey('grupo'))
                    ? [
                        {'opciones': dec},
                      ]
                    : dec;
                for (var g in grupos) {
                  for (var o in g['opciones']) {
                    String varFoto = o['foto_path']?.toString() ?? "";
                    if (varFoto.isNotEmpty && varFoto.startsWith('http')) {
                      encolarDescargaFoto(varFoto, "$pathBoxi/Variantes");
                    }
                  }
                }
              } catch (_) {}
            }
          }
        }
      }

      // 3c. Encolar y Descargar Productos Inactivos
      if (datos['productos_inactivos'] != null) {
        final prodsInactivos = _extraerLista(datos['productos_inactivos']);
        for (var p in prodsInactivos) {
          if (p != null && p is Map) {
            final Map<String, dynamic> mapBruto = _extraerMapa(p);
            if (mapBruto['variantes'] != null &&
                mapBruto['variantes'] is! String) {
              mapBruto['variantes'] = jsonEncode(mapBruto['variantes']);
            }

            Map<String, dynamic> mapLimpio = {};
            mapBruto.forEach((k, v) {
              if (colsProds.contains(k)) mapLimpio[k] = v;
            });

            int prodInactId = (mapLimpio['id'] as num?)?.toInt() ?? -1;
            if (prodInactId != -1) {
              final prodExistente = await dbLocal.query(
                'productos',
                columns: ['precio_compra', 'proveedor_id'],
                where: 'id = ?',
                whereArgs: [prodInactId],
              );
              if (prodExistente.isNotEmpty) {
                double pcExistente =
                    (prodExistente.first['precio_compra'] as num?)
                        ?.toDouble() ??
                    0.0;
                double pcNube =
                    (mapLimpio['precio_compra'] as num?)?.toDouble() ?? 0.0;
                if (pcExistente > 0 && pcNube <= 0) {
                  mapLimpio['precio_compra'] = pcExistente;
                }
                if (prodExistente.first['proveedor_id'] != null &&
                    mapLimpio['proveedor_id'] == null) {
                  mapLimpio['proveedor_id'] =
                      prodExistente.first['proveedor_id'];
                }
              }
            }
            mapLimpio['precio_compra'] ??= 0;

            batch.insert(
              'productos',
              mapLimpio,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );

            String mainFoto = mapBruto['foto_path']?.toString() ?? "";
            if (mainFoto.isNotEmpty && mainFoto.startsWith('http')) {
              descargarFotoIndividualEnSegundoPlano(mainFoto, pathBoxi);
            }

            if (mapBruto['variantes'] != null) {
              try {
                List<dynamic> dec = mapBruto['variantes'] is String
                    ? jsonDecode(mapBruto['variantes'])
                    : mapBruto['variantes'];
                var grupos = (dec.isNotEmpty && !dec[0].containsKey('grupo'))
                    ? [
                        {'opciones': dec},
                      ]
                    : dec;
                for (var g in grupos) {
                  for (var o in g['opciones']) {
                    String varFoto = o['foto_path']?.toString() ?? "";
                    if (varFoto.isNotEmpty && varFoto.startsWith('http')) {
                      descargarFotoIndividualEnSegundoPlano(
                        varFoto,
                        "$pathBoxi/Variantes",
                      );
                    }
                  }
                }
              } catch (_) {}
            }
          }
        }
      }

      await batch.commit(noResult: true);
      debugPrint(
        "✅ Catálogo e inventario descargados e insertados en SQLite con éxito.",
      );
    } catch (e) {
      debugPrint("Error importando desde RTDB con Batch: $e");
    }
  }

  static Future<void> sincronizarBaseDatosHaciaNube() async {
    if (_uid == null || !await tieneInternet()) return;
    try {
      await respaldarDatosPrivadosRTDB();
      await compilarYSubirCatalogoRTDB();
      debugPrint("✅ Base de datos respaldada exitosamente hacia Realtime Database.");
    } catch (e) {
      debugPrint("Error respaldando base de datos a RTDB: $e");
    }
  }

  static Future<void> descargarPerfilNube(String uid) async {
    if (!await tieneInternet()) return;
    try {
      final doc = await _db.collection('usuarios').doc(uid).get();
      if (!doc.exists) return;
      final data = doc.data()!;
      final prefs = await SharedPreferences.getInstance();

      if (data.containsKey('nombre_negocio')) {
        String nom = data['nombre_negocio'].toString();
        if (nom.isNotEmpty && nom != "MI NEGOCIO" && nom != "NOMBREDETUNEGOCIOAQUI") {
          await prefs.setString('nombre_negocio', nom);
        }
      }

      String logoFromCloud = (data['logo_base64'] ?? data['logo_path'] ?? '').toString();
      if (logoFromCloud.isNotEmpty) {
        await prefs.setString('logo_path', logoFromCloud);
      }

      if (data.containsKey('whatsapp_admin')) {
        String wa = data['whatsapp_admin'].toString();
        await prefs.setString('whatsapp_admin', wa);
        
        String indicativo = "";
        String numeroLocal = wa;

        if (wa.startsWith('1') && wa.length == 11) {
          indicativo = '1';
          numeroLocal = wa.substring(1);
        } else if (wa.length >= 12) {
          indicativo = wa.substring(0, wa.length - 10);
          numeroLocal = wa.substring(wa.length - 10);
        } else if (wa.length == 11) {
          indicativo = wa.substring(0, 2);
          numeroLocal = wa.substring(2);
        }

        await prefs.setString('whatsapp_admin_indicativo', indicativo);
        await prefs.setString('whatsapp_admin_numero', numeroLocal);
      }
    } catch (e) {
      if (_esErrorCuota(e)) {
        debugPrint('🚨 CUOTA FIRESTORE EXCEDIDA en perfil. Leyendo desde RTDB local/nodo...');
        await importarCatalogoDesdeRTDB(uid);
      } else {
        debugPrint('Error cargando perfil: $e');
      }
    }
  }

  static Future<void> actualizarPerfilNegocioNube(
    String nombre,
    String logo,
  ) async {
    if (_uid == null) return;
    try {
      if (!await tieneInternet()) return;

      // Actualiza ÚNICAMENTE el nodo de negocio en RTDB sin tocar ni arriesgar productos
      DatabaseReference refNegocio = FirebaseDatabase.instance.ref(
        "catalogos_web/$_uid/negocio",
      );
      await refNegocio.update({'nombre_negocio': nombre, 'logo_base64': logo});

      await _db.collection('usuarios').doc(_uid).set({
        'nombre_negocio': nombre,
        'logo_base64': logo,
        'ultima_modificacion': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint("Error actualizando perfil: $e");
    }
  }

  static Future<String> subirImagenACloudinary(String imageSource) async {
    if (imageSource.startsWith('http')) return imageSource;

    File imageFile;
    bool isTemp = false;

    if (imageSource.length > 500) {
      final tempDir = Directory.systemTemp;
      final bytes = base64Decode(imageSource);
      imageFile = File('${tempDir.path}/temp_up_${DateTime.now().millisecondsSinceEpoch}.png');
      await imageFile.writeAsBytes(bytes);
      isTemp = true;
    } else {
      imageFile = File(imageSource);
    }

    if (!imageFile.existsSync()) return "";

    try {
      Uint8List bytes = await imageFile.readAsBytes();
      if (bytes.length > 300 * 1024) {
        bytes = await _comprimirImagenLocal(bytes);
        final tempDir = Directory.systemTemp;
        final compFile = File('${tempDir.path}/temp_comp_${DateTime.now().millisecondsSinceEpoch}.png');
        await compFile.writeAsBytes(bytes);
        if (isTemp && imageFile.existsSync()) await imageFile.delete();
        imageFile = compFile;
        isTemp = true;
      }
    } catch (_) {}

    if (!imageFile.existsSync()) return "";

    const String cloudName = 'fdvjsavu';
    const String uploadPreset = 'boxi_fotos';
    final url = Uri.parse('https://api.cloudinary.com/v1_1/$cloudName/image/upload');
    
    try {
      final request = http.MultipartRequest('POST', url)
        ..fields['upload_preset'] = uploadPreset
        ..files.add(await http.MultipartFile.fromPath('file', imageFile.path));

      final response = await request.send();
      final responseData = await response.stream.bytesToString();
      final data = jsonDecode(responseData);

      if (isTemp && imageFile.existsSync()) await imageFile.delete();

      if (response.statusCode == 200) {
        return data['secure_url']; 
      }
      return "";
    } catch (e) {
      return "";
    }
  }

  static bool _migrandoACloudinary = false;

  static Future<void> migrarTodoACloudinary() async {
    final user = _auth.currentUser;
    if (user == null) return;
    final uid = user.uid;

    final db = await DBHelper.instance.database;
    final prefs = await SharedPreferences.getInstance();

    if (_migrandoACloudinary) {
      debugPrint("⏳ Ya hay una migración a Cloudinary activa. Bloqueando intento duplicado.");
      return;
    }

    bool yaMigrado = prefs.getBool('migracion_cloudinary_completada_$uid') ?? false;
    if (yaMigrado) return;

    _migrandoACloudinary = true;

    try {
      final prods = await db.query('productos');
      if (prods.isEmpty) {
        debugPrint(
          "🛡️ Sin productos locales para migrar. Cancelada llamada a Cloudinary.",
        );
        _migrandoACloudinary = false;
        return;
      }

      debugPrint(
        "🚀 Iniciando migración de imágenes locales/Base64 a Cloudinary...",
      );

      // 1. Migrar Fotos Principales de Productos
      for (var p in prods) {
        String foto = p['foto_path']?.toString() ?? "";
        if (foto.isEmpty || foto.startsWith('http')) continue;

        String nuevaUrl = "";
        File? tempFile;

        try {
          if (foto.length > 500) {
            tempFile = await _base64ATempFile(foto, "prod_${p['id']}");
            nuevaUrl = await subirImagenACloudinary(tempFile.path);
          } else if (File(foto).existsSync()) {
            nuevaUrl = await subirImagenACloudinary(foto);
          }

          if (nuevaUrl.isNotEmpty) {
            await db.update('productos', {'foto_path': nuevaUrl}, where: 'id = ?', whereArgs: [p['id']]);
            Map<String, dynamic> pActualizado = Map.from(p)..['foto_path'] = nuevaUrl;
            guardarProductoNube(pActualizado);
          }
        } catch (e) {
          debugPrint("Error migrando foto de producto ${p['id']}: $e");
        } finally {
          if (tempFile != null && tempFile.existsSync()) {
            await tempFile.delete();
          }
        }
      }

      // 2. Migrar Fotos de Variantes (Directo desde el JSON)
      final prodsActualizados = await db.query('productos');
      for (var p in prodsActualizados) {
        String variantesJson = p['variantes']?.toString() ?? "";
        if (variantesJson.length > 5) {
          bool varCambiada = false;
          List<dynamic> dec = jsonDecode(variantesJson);
          
          var grupos = (dec.isNotEmpty && !dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
          
          for (var g in grupos) {
            for (var o in g['opciones']) {
              String foto = o['foto_path']?.toString() ?? "";
              if (foto.isEmpty || foto.startsWith('http')) continue;

              String nuevaUrl = "";
              File? tempFile;
              try {
                if (foto.length > 500) {
                  tempFile = await _base64ATempFile(foto, "var_${p['id']}");
                  nuevaUrl = await subirImagenACloudinary(tempFile.path);
                } else if (File(foto).existsSync()) {
                  nuevaUrl = await subirImagenACloudinary(foto);
                }

                if (nuevaUrl.isNotEmpty) {
                  o['foto_path'] = nuevaUrl;
                  varCambiada = true;
                }
              } catch (e) {
                debugPrint("Error migrando foto de variante: $e");
              } finally {
                if (tempFile != null && tempFile.existsSync()) await tempFile.delete();
              }
            }
          }

          if (varCambiada) {
            String nuevoJson = jsonEncode(dec);
            await db.update('productos', {'variantes': nuevoJson}, where: 'id = ?', whereArgs: [p['id']]);
            Map<String, dynamic> pActualizado = Map.from(p)..['variantes'] = nuevoJson;
            guardarProductoNube(pActualizado);
          }
        }
      }

      // 3. Subir el super JSON unificado y limpio a RTDB
      await compilarYSubirCatalogoRTDB();

      // 4. Guardamos la bandera
      await prefs.setBool('migracion_cloudinary_completada_$uid', true);
      debugPrint("✅ Migración global a Cloudinary finalizada con éxito.");

    } catch (e) {
      debugPrint("❌ Error crítico en la migración a Cloudinary: $e");
    } finally {
      _migrandoACloudinary = false; 
    }
  }

  static Future<File> _base64ATempFile(String b64, String prefix) async {
    final tempDir = Directory.systemTemp;
    final bytes = base64Decode(b64);
    final file = File('${tempDir.path}/${prefix}_${DateTime.now().millisecondsSinceEpoch}.png');
    await file.writeAsBytes(bytes);
    return file;
  }

  static Future<void> compilarYSubirCatalogoRTDB() async {
    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user == null) return;

      final db = await DBHelper.instance.database;

      // 🛑 ESCUDO ANTI-BORRADO DESTRUCTIVO:
      // Si la base de datos local SQLite está vacía, NUNCA sobreescribir la nube.
      final prodCheck = await db.query('productos', limit: 1);
      final catCheck = await db.query('categorias', limit: 1);
      if (prodCheck.isEmpty && catCheck.isEmpty) {
        debugPrint(
          "🛑 ESCUDO ACTIVO: SQLite está vacío. Prohibido sobreescribir Realtime Database.",
        );
        return;
      }

      final prefs = await SharedPreferences.getInstance();
      
      bool esPremium = prefs.getBool('es_premium') ?? false;
      bool hayInternet = await tieneInternet();

      // 1. Saneamos el LOGO
      String logo = prefs.getString('logo_path') ?? "";
      if (logo.isNotEmpty && !logo.startsWith('http')) {
        if (esPremium && hayInternet) {
          String urlLogo = await subirImagenACloudinary(logo);
          if (urlLogo.isNotEmpty) {
            logo = urlLogo;
            await prefs.setString('logo_path', logo);
            await actualizarPerfilNegocioNube(
              prefs.getString('nombre_negocio') ?? "MI NEGOCIO", 
              logo
            );
          } else if (logo.length > 5000) {
            logo = ""; 
          }
        } else {
          if (logo.length > 5000) logo = ""; 
        }
      }

      final negocioData = {
        'nombre_negocio': prefs.getString('nombre_negocio') ?? "MI NEGOCIO",
        'logo_base64': logo,
        'email': user.email ?? "",
        'whatsapp_admin': prefs.getString('whatsapp_admin') ?? "",
        'es_premium': esPremium,
        'es_de_por_vida': prefs.getBool('es_de_por_vida') ?? false,
        'fecha_vencimiento': prefs.getString('fecha_vencimiento_premium'),
      };

      // 2. Obtener Categorías Activas e Inactivas
      final catSnap = await db.query('categorias', orderBy: 'orden ASC');
      List<Map<String, dynamic>> categorias = [];
      List<Map<String, dynamic>> categoriasInactivas = [];
      for (var row in catSnap) {
        if (row['activo'] == null || row['activo'] == 1 || row['activo'] == '1') {
          categorias.add(Map<String, dynamic>.from(row));
        } else {
          categoriasInactivas.add(Map<String, dynamic>.from(row));
        }
      }

      // 3. Obtener Productos Activos
      final prodSnap = await db.query('productos', where: 'activo = 1', orderBy: 'orden ASC, id DESC');
      List<Map<String, dynamic>> productos = [];
      Set<String> catsDesdeProductos = {};
      Map<String, String> fotosVariantesCache = {}; 

      for (var row in prodSnap) {
        var map = Map<String, dynamic>.from(row);
        String foto = map['foto_path']?.toString() ?? "";
        
        if (map['categoria'] != null && map['categoria'].toString().isNotEmpty) {
          catsDesdeProductos.add(map['categoria'].toString());
        }

        if (foto.isNotEmpty && !foto.startsWith('http')) {
           if (esPremium && hayInternet) {
             String urlFoto = await subirImagenACloudinary(foto);
             if (urlFoto.isNotEmpty) {
               map['foto_path'] = urlFoto;
               await db.update('productos', {'foto_path': urlFoto}, where: 'id = ?', whereArgs: [map['id']]);
             } else {
               map['foto_path'] = ""; 
             }
           } else {
             map['foto_path'] = "";
           }
        }

        if (map['variantes'] != null && map['variantes'].toString().length > 5) {
          try {
            dynamic dec = jsonDecode(map['variantes']);
            if (dec is List && dec.isNotEmpty) {
              var grupos = (!dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
              bool varActualizada = false;
              
              for (int gIdx = 0; gIdx < grupos.length; gIdx++) {
                var g = grupos[gIdx];
                if (g == null || g['opciones'] == null || g['opciones'] is! List) continue;
                List<dynamic> opciones = g['opciones'];

                for (int oIdx = 0; oIdx < opciones.length; oIdx++) {
                  var o = opciones[oIdx];
                  if (o == null || o is! Map) continue;
                  String varFoto = o['foto_path']?.toString() ?? "";
                  
                  if (varFoto.isNotEmpty && !varFoto.startsWith('http')) {
                    if (esPremium && hayInternet) {
                      String urlVar = await subirImagenACloudinary(varFoto);
                      if (urlVar.isNotEmpty) {
                        opciones[oIdx]['foto_path'] = urlVar;
                        fotosVariantesCache["${map['id']}_${gIdx}_${oIdx}"] = urlVar;
                        varActualizada = true;
                      } else {
                        opciones[oIdx]['foto_path'] = "";
                      }
                    } else {
                      opciones[oIdx]['foto_path'] = "";
                    }
                  } else if (varFoto.startsWith('http')) {
                     fotosVariantesCache["${map['id']}_${gIdx}_${oIdx}"] = varFoto;
                  }
                }
              }
              
              if (varActualizada) {
                 String nuevoJson = jsonEncode(dec);
                 await db.update('productos', {'variantes': nuevoJson}, where: 'id = ?', whereArgs: [map['id']]);
              }
              map['variantes'] = dec;
            }
          } catch (e) {
            debugPrint("⚠️ Error procesando variantes de producto activo ${map['id']}: $e");
          }
        }

        productos.add(map);
      }

      // 4. Obtener Productos Inactivos
      final prodInactivosSnap = await db.query('productos', where: 'activo = 0', orderBy: 'orden ASC, id DESC');
      List<Map<String, dynamic>> productosInactivos = [];

      for (var row in prodInactivosSnap) {
        var map = Map<String, dynamic>.from(row);
        String foto = map['foto_path']?.toString() ?? "";

        if (foto.isNotEmpty && !foto.startsWith('http')) {
           if (esPremium && hayInternet) {
             String urlFoto = await subirImagenACloudinary(foto);
             if (urlFoto.isNotEmpty) {
              map['foto_path'] = urlFoto;
              await db.update(
                'productos',
                {'foto_path': urlFoto},
                where: 'id = ?',
                whereArgs: [map['id']],
              );
            } else {
               map['foto_path'] = ""; 
             }
           } else {
             map['foto_path'] = "";
           }
        }

        if (map['variantes'] != null && map['variantes'].toString().length > 5) {
          try {
            dynamic dec = jsonDecode(map['variantes']);
            if (dec is List && dec.isNotEmpty) {
              var grupos = (!dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
              bool varActualizada = false;
              
              for (int gIdx = 0; gIdx < grupos.length; gIdx++) {
                var g = grupos[gIdx];
                if (g == null || g['opciones'] == null || g['opciones'] is! List) continue;
                List<dynamic> opciones = g['opciones'];

                for (int oIdx = 0; oIdx < opciones.length; oIdx++) {
                  var o = opciones[oIdx];
                  if (o == null || o is! Map) continue;
                  String varFoto = o['foto_path']?.toString() ?? "";
                  
                  if (varFoto.isNotEmpty && !varFoto.startsWith('http')) {
                    if (esPremium && hayInternet) {
                      String urlVar = await subirImagenACloudinary(varFoto);
                      if (urlVar.isNotEmpty) {
                        opciones[oIdx]['foto_path'] = urlVar;
                        fotosVariantesCache["${map['id']}_${gIdx}_${oIdx}"] = urlVar;
                        varActualizada = true;
                      } else {
                        opciones[oIdx]['foto_path'] = "";
                      }
                    } else {
                      opciones[oIdx]['foto_path'] = "";
                    }
                  } else if (varFoto.startsWith('http')) {
                     fotosVariantesCache["${map['id']}_${gIdx}_${oIdx}"] = varFoto;
                  }
                }
              }
              
              if (varActualizada) {
                 String nuevoJson = jsonEncode(dec);
                 await db.update('productos', {'variantes': nuevoJson}, where: 'id = ?', whereArgs: [map['id']]);
              }
              map['variantes'] = dec;
            }
          } catch (e) {
            debugPrint("⚠️ Error procesando variantes de producto inactivo ${map['id']}: $e");
          }
        }

        productosInactivos.add(map);
      }

      if (categorias.isEmpty && catsDesdeProductos.isNotEmpty) {
        int i = 0;
        for (String c in catsDesdeProductos) {
          categorias.add({'id': i, 'nombre': c, 'activo': 1, 'orden': i});
          i++;
        }
      }

      // Armar y subir JSON
      Map<String, dynamic> superJson = {
        'negocio': negocioData,
        'categorias': categorias,
        'categorias_inactivas': categoriasInactivas,
        'productos': productos,
        'productos_inactivos': productosInactivos,
        'fotosVariantesCache': fotosVariantesCache,
        'ultima_actualizacion': DateTime.now().toIso8601String()
      };

      // 🔥 1. SUBIR CATÁLOGO A RTDB
      DatabaseReference ref = FirebaseDatabase.instance.ref(
        "catalogos_web/${user.uid}",
      );
      await ref.set(superJson);

      // 🛑 Guarda la fecha para que el teléfono no intente auto-descargar su propia subida
      await prefs.setString(
        'rt_timestamp_catalogo_${user.uid}',
        superJson['ultima_actualizacion'],
      );

      // 🔥 2. ACTUALIZAR SYNC TRIGGERS PARA ALERTAR A LA WEB Y OTROS DISPOSITIVOS
      DatabaseReference refTrigger = FirebaseDatabase.instance.ref("sync_triggers/${user.uid}");
      await refTrigger.update({
        'productos': ServerValue.timestamp,
        'catalogos_web': ServerValue.timestamp,
      });

      debugPrint("✅ Catálogo y sync_triggers compilados y subidos a RTDB exitosamente.");
    } catch (e) {
      debugPrint("❌ Error subiendo catálogo a RTDB: $e");
    }
  }

  static Future<void> migrarVariantesAlJSONyCarpetas() async {
    final prefs = await SharedPreferences.getInstance();
    
    if (prefs.getBool('migracion_definitiva_completa_v6') ?? false) {
      return; 
    }

    debugPrint("🚀 ==================================================");
    debugPrint("🚀 INICIANDO MIGRACIÓN Y RESCATE DE FOTOS DE VARIANTES...");
    debugPrint("🚀 ==================================================");

    final db = await DBHelper.instance.database;
    bool esPremium = prefs.getBool('es_premium') ?? false;
    final user = _auth.currentUser;

    // --- 1. RESCATE DE FOTOS DESDE FIRESTORE ---
    if (esPremium && user != null && await tieneInternet()) {
      try {
        final fotosSnap = await _db
            .collection('usuarios')
            .doc(user.uid)
            .collection('fotos_variantes')
            .get()
            .timeout(const Duration(seconds: 10));

        if (fotosSnap.docs.isNotEmpty) {
          debugPrint("☁️ Rescatando ${fotosSnap.docs.length} URLs de Cloudinary desde Firestore...");
          Map<String, List<Map<String, dynamic>>> fotosPorProd = {};
          
          for (var doc in fotosSnap.docs) {
            var f = doc.data();
            String pid = f['producto_id'].toString();
            fotosPorProd.putIfAbsent(pid, () => []).add(f);
          }

          final Batch batchLocal = db.batch();
          bool huboCambiosEnNube = false;

          for (String pid in fotosPorProd.keys) {
            final pRes = await db.query('productos', where: 'id = ?', whereArgs: [pid]);
            if (pRes.isEmpty) continue;

            var p = Map<String, dynamic>.from(pRes.first);
            String varStr = p['variantes']?.toString() ?? "";
            
            if (varStr.length > 5) {
              try {
                dynamic dec = jsonDecode(varStr);
                bool cambiado = false;
                
                for (var f in fotosPorProd[pid]!) {
                  int gIdx = f['grupo_index'] as int;
                  int oIdx = f['opcion_index'] as int;
                  String fotoUrl = f['foto_base64']?.toString() ?? "";
                  
                  if (fotoUrl.isNotEmpty && dec != null) {
                    if (dec.isNotEmpty && !dec[0].containsKey('grupo')) {
                       if (oIdx < dec.length && dec[oIdx] is Map) { 
                         dec[oIdx]['foto_path'] = fotoUrl; 
                         cambiado = true; 
                       }
                    } else {
                       if (gIdx < dec.length && dec[gIdx] is Map && dec[gIdx]['opciones'] is List) {
                         List ops = dec[gIdx]['opciones'];
                         if (oIdx < ops.length && ops[oIdx] is Map) {
                           ops[oIdx]['foto_path'] = fotoUrl; 
                           cambiado = true;
                         }
                       }
                    }
                  }
                }
                
                if (cambiado) {
                  String nuevoJson = jsonEncode(dec);
                  batchLocal.update('productos', {'variantes': nuevoJson}, where: 'id = ?', whereArgs: [pid]);
                  huboCambiosEnNube = true;

                  try {
                    await _db.collection('usuarios').doc(user.uid).collection('productos').doc(pid).update({
                      'variantes': nuevoJson,
                      'ultima_modificacion': FieldValue.serverTimestamp()
                    });
                  } catch (_) {}
                }
              } catch (e) {
                debugPrint("⚠️ Error procesando variantes en rescate: $e");
              }
            }
          }
          
          if (huboCambiosEnNube) {
            await batchLocal.commit(noResult: true);
          }

          final batchDelete = _db.batch();
          for (var doc in fotosSnap.docs) {
            batchDelete.delete(doc.reference);
          }
          try {
            await batchDelete.commit();
          } catch (_) {}
        }
      } catch (e) {
        if (_esErrorCuota(e)) {
          debugPrint("🚨 CUOTA EXCEDIDA al rescatar fotos variantes de Firestore. Continuando desde RTDB...");
        } else {
          debugPrint("❌ Error rescatando fotos: $e");
        }
      }
    }

    // --- 2. MOVER CARPETAS A LA GALERÍA PÚBLICA ---
    try {
      String pathBoxi = prefs.getString('local_boxi_path') ?? "/storage/emulated/0/Pictures/Boxi";
      Directory baseDir = Directory(pathBoxi);
      if (!await baseDir.exists()) await baseDir.create(recursive: true);
      
      final varDir = Directory('${baseDir.path}/Variantes');
      if (!await varDir.exists()) await varDir.create(recursive: true);

      final prods = await db.query('productos');
      int fotosMovidas = 0;
      
      final Batch batchActualizaciones = db.batch();
      bool huboActualizacionesLocales = false;

      for (var p in prods) {
        String foto = p['foto_path']?.toString() ?? "";
        String variantesJson = p['variantes']?.toString() ?? "";
        bool actualizado = false;
        
        if (foto.isNotEmpty && !foto.startsWith('http') && foto.length < 500 && !foto.contains(baseDir.path)) {
          File oldFile = File(foto);
          if (await oldFile.exists()) {
            File newFile = await oldFile.copy('${baseDir.path}/${foto.split('/').last}');
            foto = newFile.path;
            actualizado = true;
            fotosMovidas++;
          }
        }

        if (variantesJson.length > 5) {
          try {
            dynamic dec = jsonDecode(variantesJson);
            bool varCambiada = false;
            
            if (dec != null && dec.isNotEmpty) {
              var grupos = (!dec[0].containsKey('grupo')) ? [{'opciones': dec}] : dec;
              for (var g in grupos) {
                 if (g == null || g['opciones'] == null || g['opciones'] is! List) continue;
                 for (var o in g['opciones']) {
                   if (o == null || o is! Map) continue;
                   String vFoto = o['foto_path']?.toString() ?? "";
                   if (vFoto.isNotEmpty && !vFoto.startsWith('http') && vFoto.length < 500 && !vFoto.contains(varDir.path)) {
                      File oldFile = File(vFoto);
                      if (await oldFile.exists()) {
                        File newFile = await oldFile.copy('${varDir.path}/${vFoto.split('/').last}');
                        o['foto_path'] = newFile.path;
                        varCambiada = true;
                        fotosMovidas++;
                      }
                   }
                 }
              }
            }
            if (varCambiada) {
              variantesJson = jsonEncode(dec);
              actualizado = true;
            }
          } catch (e) {
            debugPrint("⚠️ Error procesando JSON de variantes en archivo físico: $e");
          }
        }

        if (actualizado) {
          batchActualizaciones.update('productos', {'foto_path': foto, 'variantes': variantesJson}, where: 'id = ?', whereArgs: [p['id']]);
          huboActualizacionesLocales = true;
        }
      }
      
      if (huboActualizacionesLocales) {
        await batchActualizaciones.commit(noResult: true);
      }
      
      await prefs.setBool('migracion_definitiva_completa_v6', true);
      debugPrint("✅ Saneamiento físico local completado ($fotosMovidas fotos movidas).");
    } catch (e) {
      debugPrint("❌ Error en respaldo físico: $e");
    }
  }

  static final Set<String> _descargasActivas = {};

  static final List<Map<String, String>> _colaDescargas = [];
  static int _descargasEnProgreso = 0;
  static const int _maxDescargasSimultaneas = 3;

  static void encolarDescargaFoto(String url, String localPath) {
    if (url.isEmpty || !url.startsWith('http')) return;
    _colaDescargas.add({'url': url, 'path': localPath});
    _procesarColaDescargas();
  }

  static void _procesarColaDescargas() async {
    if (_descargasEnProgreso >= _maxDescargasSimultaneas || _colaDescargas.isEmpty) {
      return;
    }

    final item = _colaDescargas.removeAt(0);
    _descargasEnProgreso++;

    try {
      await descargarFotoIndividualEnSegundoPlano(item['url']!, item['path']!);
    } catch (_) {} finally {
      _descargasEnProgreso--;
      _procesarColaDescargas();
    }
  }

  static Future<String?> obtenerRutaLegibleSegura(String urlOPath) async {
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

    final prefs = await SharedPreferences.getInstance();
    Directory? extDir;
    if (Platform.isAndroid) {
      try { extDir = await getExternalStorageDirectory(); } catch (_) {}
    }
    extDir ??= await getApplicationDocumentsDirectory();
    String pathBoxi = prefs.getString('local_boxi_path') ?? "${extDir.path}/Boxi";

    final candidatos = [
      File('$pathBoxi/$nameWithExt'),
      File('$pathBoxi/$id.png'),
      File('$pathBoxi/$id.jpg'),
      File('$pathBoxi/Variantes/$nameWithExt'),
      File('$pathBoxi/Variantes/$id.png'),
      File('$pathBoxi/Variantes/$id.jpg'),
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

  static Future<void> descargarFotoIndividualEnSegundoPlano(String url, String localPath) async {
    if (!url.startsWith('http')) return;
    if (_descargasActivas.contains(url)) return;

    String? existente = await obtenerRutaLegibleSegura(url);
    if (existente != null) return;

    _descargasActivas.add(url);

    try {
      String name = url.split('/').last.split('?').first;
      if (!name.contains('.')) name += '.jpg';

      final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 6));
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        Directory dir = Directory(localPath);
        if (!await dir.exists()) await dir.create(recursive: true);

        File f = File('$localPath/$name');
        await f.writeAsBytes(res.bodyBytes); // Eliminado flush: true para evitar congelamientos
        debugPrint("✅ Imagen guardada correctamente: ${f.path}");
      }
    } catch (e) {
      debugPrint("Error descargando foto en segundo plano: $e");
    } finally {
      _descargasActivas.remove(url);
    }
  }

  // 🔥 AUTO-DETECTOR Y SINCRONIZADOR DE BORRADOS Y PRODUCTOS SQLITE -> RTDB
  static Future<void> sincronizarCatalogoLocalSiExiste() async {
    final uid = _auth.currentUser?.uid;
    if (uid == null || !await tieneInternet()) return;
    try {
      // 1. Si borraste algo directamente desde la consola web de Firebase, eliminarlo de SQLite
      await sincronizarBorradosFisicos(uid, 'productos');

      final db = await DBHelper.instance.database;
      final countRes = await db.rawQuery('SELECT COUNT(*) as cant FROM productos');
      int cantProds = Sqflite.firstIntValue(countRes) ?? 0;

      if (cantProds > 0) {
        debugPrint("📦 Detector: $cantProds productos en SQLite local. Sincronizando catálogo a RTDB...");
        await compilarYSubirCatalogoRTDB();
      }
    } catch (e) {
      debugPrint("Error auto-sincronizando inventario local hacia la nube: $e");
    }
  }
  
  static Future<void> guardarProductoNube(Map<String, dynamic> p) async =>
      _escribir(tabla: 'productos', docId: p['id'].toString(), datos: p);

  static Future<void> guardarClienteNube(Map<String, dynamic> c) async =>
      _escribir(tabla: 'clientes', docId: c['id'].toString(), datos: c);

  static Future<void> eliminarClienteNube(int id) async {
    await _eliminar(tabla: 'clientes', docId: id.toString());
    try {
      final dbLocal = await DBHelper.instance.database;
      await dbLocal.delete('puntos_clientes', where: 'cliente_id = ?', whereArgs: [id]);
      if (_uid != null) {
        ServicioFidelidad.eliminarTarjetaAcumuladaCliente(
          vendorUid: _uid!,
          tarjetaId: 'general',
          clienteLocalId: id.toString(),
        );
      }
    } catch (e) {
      debugPrint("Error eliminando tarjetas del cliente borrado: $e");
    }
  }

  static Future<void> guardarVendedorNube(Map<String, dynamic> v) async =>
      _escribir(tabla: 'vendedores', docId: v['id'].toString(), datos: v);

  static Future<void> eliminarVendedorNube(int id) async =>
      _eliminar(tabla: 'vendedores', docId: id.toString());

  static Future<void> actualizarTotalesPedidoNube(
      int id, double total, double ganancia,
      {double domicilio = 0}) async {
    await _escribir(
      tabla: 'pedidos',
      docId: id.toString(),
      datos: {
        'id': id,
        'total_venta': total,
        'ganancia_total': ganancia,
        'valor_domicilio': domicilio,
      },
    );
  }

  static Future<void> actualizarEstadoPedidoNube(
      int id, String est, {String? fechaPago}) async {
    await _escribir(
      tabla: 'pedidos',
      docId: id.toString(),
      datos: {
        'id': id, 
        'estado': est,
        if (fechaPago != null) 'fecha_pago': fechaPago,
      },
    );
  }

  static Future<void> guardarUnicoDetalleNube(
          Map<String, dynamic> d) async =>
      _escribir(
          tabla: 'detalle_pedidos',
          docId: d['id'].toString(),
          datos: d);

  static Future<void> eliminarDetallePedidoNube(int id) async =>
      _eliminar(tabla: 'detalle_pedidos', docId: id.toString());

  // ─────────────────────────────────────────────────────────────
  //  GUARDAR VENTA EN BATCH CON MANEJO DE ERRORES DE CUOTA
  // ─────────────────────────────────────────────────────────────
  static Future<void> guardarVentaCompletaBatch({
    required Map<String, dynamic> cliente,
    required Map<String, dynamic> pedido,
    required List<Map<String, dynamic>> detalles,
    required List<Map<String, dynamic>> productos,
    required Map<String, dynamic> vendedor,
  }) async {
    if (_uid == null) return;

    if (!await tieneInternet()) {
      await _encolarOperacion(
        tabla: 'clientes',
        operacion: 'set',
        docId: cliente['id'].toString(),
        datos: Map.from(cliente)..remove('archivado'),
      );
      await _encolarOperacion(
        tabla: 'pedidos',
        operacion: 'set',
        docId: pedido['id'].toString(),
        datos: Map.from(pedido)..remove('archivado'),
      );
      for (final d in detalles) {
        await _encolarOperacion(
          tabla: 'detalle_pedidos',
          operacion: 'set',
          docId: d['id'].toString(),
          datos: Map.from(d),
        );
      }
      for (final p in productos) {
        await _encolarOperacion(
          tabla: 'productos',
          operacion: 'set',
          docId: p['id'].toString(),
          datos: Map.from(p)..remove('archivado'),
        );
      }
      return;
    }

    try {
      // Directo a RTDB (Fuente de verdad en la nube)
      await respaldarDatosPrivadosRTDB();
      await compilarYSubirCatalogoRTDB();

      try {
        DatabaseReference ref = FirebaseDatabase.instance.ref("sync_triggers/$_uid");
        await ref.update({
          'clientes': ServerValue.timestamp,
          'pedidos': ServerValue.timestamp,
          'detalle_pedidos': ServerValue.timestamp,
          'productos': ServerValue.timestamp
        });
      } catch (_) {}
    } catch (e) {
      debugPrint('Error respaldando venta en RTDB: $e — encolando offline...');
      
      await _encolarOperacion(
        tabla: 'clientes',
        operacion: 'set',
        docId: cliente['id'].toString(),
        datos: Map.from(cliente)..remove('archivado'),
      );
      await _encolarOperacion(
        tabla: 'pedidos',
        operacion: 'set',
        docId: pedido['id'].toString(),
        datos: Map.from(pedido)..remove('archivado'),
      );
      for (final d in detalles) {
        await _encolarOperacion(
          tabla: 'detalle_pedidos',
          operacion: 'set',
          docId: d['id'].toString(),
          datos: Map.from(d),
        );
      }
      for (final p in productos) {
        await _encolarOperacion(
          tabla: 'productos',
          operacion: 'set',
          docId: p['id'].toString(),
          datos: Map.from(p)..remove('archivado'),
        );
      }
    }
  }

  static Future<void> guardarReporteNube(Map<String, dynamic> r) async =>
      _escribir(
          tabla: 'reportes_guardados',
          docId: r['id'].toString(),
          datos: r);

  static Future<void> guardarAjusteCapitalNube(
          Map<String, dynamic> a) async =>
      _escribir(
          tabla: 'ajustes_capital',
          docId: a['id'].toString(),
          datos: a);

  static Future<void> descargarDetallesDePedido(int pedidoId) async {
    if (_uid == null || !await tieneInternet()) return;
    try {
      final snapshot = await _db
          .collection('usuarios')
          .doc(_uid)
          .collection('detalle_pedidos')
          .where('pedido_id', isEqualTo: pedidoId)
          .get();
      if (snapshot.docs.isEmpty) return;

      final dbLocal = await DBHelper.instance.database;
      await dbLocal.transaction((txn) async {
        await txn.delete('detalle_pedidos',
            where: 'pedido_id = ?', whereArgs: [pedidoId]);
        for (final doc in snapshot.docs) {
          final Map<String, dynamic> data = Map.from(doc.data());
          data.remove('archivado');
          await txn.insert('detalle_pedidos', data,
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      });
    } catch (e) {
      if (_esErrorCuota(e)) {
        debugPrint('🚨 CUOTA EXCEDIDA al descargar detalles. Usando datos locales/RTDB...');
        await descargarDatosPrivadosRTDB();
      } else {
        debugPrint('Error descargando detalles: $e');
      }
    }
  }

  static Future<void> limpiarFantasmasNubeYLocal(String uid) async {
    if (!await tieneInternet()) return;
    try {
      final dbLocal = await DBHelper.instance.database;
      
      final fantasmas = await dbLocal.rawQuery('''
        SELECT id FROM detalle_pedidos 
        WHERE pedido_id NOT IN (SELECT id FROM pedidos)
      ''');

      if (fantasmas.isEmpty) return;

      try {
        final batch = _db.batch();
        for (var row in fantasmas) {
          String docId = row['id'].toString();
          batch.delete(_db.collection('usuarios').doc(uid).collection('detalle_pedidos').doc(docId));
        }
        await batch.commit();
      } catch (e) {
        if (_esErrorCuota(e)) {
          debugPrint("🚨 CUOTA EXCEDIDA al limpiar fantasmas en Firestore.");
        }
      }

      int borrados = await dbLocal.rawDelete('''
        DELETE FROM detalle_pedidos 
        WHERE pedido_id NOT IN (SELECT id FROM pedidos)
      ''');
      debugPrint("🧹 Fantasmas eliminados de Local: $borrados");
    } catch (e) {
      debugPrint("Error limpiando fantasmas: $e");
    }
  }

  static Future<void> guardarCategoriaNube(Map<String, dynamic> cat) async =>
      _escribir(tabla: 'categorias', docId: cat['id'].toString(), datos: cat);

  static Future<void> eliminarCategoriaNube(int id) async =>
      _eliminar(tabla: 'categorias', docId: id.toString());

  static Future<void> guardarProveedorNube(Map<String, dynamic> p) async =>
      _escribir(tabla: 'proveedores', docId: p['id'].toString(), datos: p);

  static Future<void> eliminarProveedorNube(int id) async =>
      _eliminar(tabla: 'proveedores', docId: id.toString());
  // ─────────────────────────────────────────────────────────────
  // RESPALDO EN RTDB (NATIVO EN MAPS SIN BLOQUEAR EL HILO DE DART)
  // ─────────────────────────────────────────────────────────────
  static Future<void> respaldarDatosPrivadosRTDB() async {
    if (_uid == null || !await tieneInternet()) return;
    try {
      final dbLocal = await DBHelper.instance.database;

      Map<String, dynamic> jsonPrivado = {
        'timestamp_privado': DateTime.now().millisecondsSinceEpoch
      };
      
      const tablasPrivadas = [
        'vendedores',
        'proveedores',
        'clientes',
        'pedidos',
        'detalle_pedidos',
        'reportes_guardados',
        'ajustes_capital',
      ];
      
      for (String t in tablasPrivadas) {
        // 📅 Ordena los pedidos por fecha de creación original (fecha_hora)
        String? orden = (t == 'pedidos') ? 'fecha_hora ASC' : 'id ASC';
        final data = await dbLocal.query(t, orderBy: orden);
        List<Map<String, dynamic>> listaLimpia = [];
        for(var row in data) {
           Map<String, dynamic> map = Map.from(row);
           map.forEach((k, v) {
             if (v is Uint8List) map[k] = base64Encode(v); 
           });
           listaLimpia.add(map);
        }
        jsonPrivado[t] = listaLimpia;
      }
      
      final ref = FirebaseDatabase.instance.ref("datos_privados/$_uid");
      // 🔥 Guardar como Map directamente (Nativo de Firebase, 0 lag en Dart)
      await ref.set(jsonPrivado);
    } catch (e) {
      debugPrint("Error respaldando datos privados en RTDB: $e");
    }
  }

  // ─────────────────────────────────────────────────────────────
  // FIRESTORE SYNC DESACTIVADO (PROTECCIÓN TOTAL DE CUOTA)
  // ─────────────────────────────────────────────────────────────
  static Future<void> migrarYRecuperarDesdeFirestore(String uid, {bool force = false}) async {
    debugPrint("🛡️ Petición desviada a Realtime Database para proteger la cuota de Firestore.");
    await descargarDatosPrivadosRTDB();
    await importarCatalogoDesdeRTDB(uid);
  }

  static StreamSubscription? escucharCambiosNubeRTDB(Function() onUpdate) {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return null;

    // 🔥 AHORRO DE 99% DE ANCHO DE BANDA: Escucha un trigger liviano de 8 bytes en vez de todo el catálogo
    DatabaseReference ref = FirebaseDatabase.instance.ref(
      "sync_triggers/$uid/catalogos_web",
    );
    return ref.onValue.listen((event) {
      if (event.snapshot.exists) {
        onUpdate();
      }
    });
  }

  static Future<void> eliminarImagenCloudinaryYLocal(String pathOrUrl) async {
    if (pathOrUrl.isEmpty) return;

    try {
      if (!pathOrUrl.startsWith('http')) {
        final file = File(pathOrUrl);
        if (file.existsSync() && pathOrUrl.contains('/Boxi')) {
          await file.delete();
          debugPrint("🗑️ Archivo local eliminado del disco: $pathOrUrl");
        }
      } else {
        final prefs = await SharedPreferences.getInstance();
        String? localBoxiPath = prefs.getString('local_boxi_path');
        if (localBoxiPath != null) {
          String name = pathOrUrl.split('/').last;
          File localFile = File('$localBoxiPath/$name');
          if (localFile.existsSync()) await localFile.delete();
          File localFileVar = File('$localBoxiPath/Variantes/$name');
          if (localFileVar.existsSync()) await localFileVar.delete();
        }
      }
    } catch (e) {
      debugPrint("Error eliminando archivos locales de disco: $e");
    }
  }
}