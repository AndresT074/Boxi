import 'dart:async';
import 'package:flutter/material.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:ui';

import 'servicio_nube.dart'; 

class PantallaPremium extends StatefulWidget {
  const PantallaPremium({super.key});

  static Future<bool> verificarExpiracionSuscripcion() async {
    final prefs = await SharedPreferences.getInstance();
    bool esPremium = prefs.getBool('es_premium') ?? false;
    if (!esPremium) return false;

    bool esDePorVida = prefs.getBool('es_de_por_vida') ?? false;
    if (esDePorVida) return true; // Nunca vence

    String? fechaVencStr = prefs.getString('fecha_vencimiento_premium');
    if (fechaVencStr != null) {
      DateTime? fechaVenc = DateTime.tryParse(fechaVencStr);
      if (fechaVenc != null && DateTime.now().isAfter(fechaVenc)) {
        // Suscripción vencida: degradar a cuenta gratuita
        await prefs.setBool('es_premium', false);
        await prefs.remove('fecha_vencimiento_premium');

        final user = FirebaseAuth.instance.currentUser;
        if (user != null) {
          try {
            await FirebaseFirestore.instance
                .collection('usuarios')
                .doc(user.uid)
                .set({
                  'es_premium': false,
                  'motivo_degradacion': 'suscripcion_vencida',
                }, SetOptions(merge: true));
          } catch (_) {}
        }
        return false;
      }
    }
    return true;
  }

  @override
  State<PantallaPremium> createState() => _PantallaPremiumState();
}

class _PantallaPremiumState extends State<PantallaPremium> {
  final InAppPurchase _iap = InAppPurchase.instance;
  bool _procesando = false;
  bool _cargandoTienda = true; 
  bool _yaEsPro = false; // 👈 NUEVO: Estado si ya es usuario Premium
  static const String idDePorVida = 'boxi_premium_pro';
  static const String idMensual = 'boxi_sub_mensual';
  static const String idTrimestral = 'boxi_sub_trimestral';
  static const String idAnual = 'boxi_sub_anual';

  static const Set<String> _kIds = {
    idDePorVida,
    idMensual,
    idTrimestral,
    idAnual,
  };

  final Map<String, ProductDetails> _productosDisponibles = {};
  String _planSeleccionado = idDePorVida;
  StreamSubscription<List<PurchaseDetails>>? _subscription;

  @override
  void initState() {
    super.initState();
    
    final Stream<List<PurchaseDetails>> purchaseUpdated = _iap.purchaseStream;
    _subscription = purchaseUpdated.listen((purchaseDetailsList) {
      _listenToPurchaseUpdated(purchaseDetailsList);
    }, onDone: () => _subscription?.cancel(), onError: (error) {
      debugPrint("Error en stream: $error");
    });

    _comprobarSiYaEsProLocal();
    _cargarPrecioReal();
    _verificarLicenciaReal(); 
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  Future<void> _comprobarSiYaEsProLocal() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() {
        _yaEsPro = prefs.getBool('es_premium') ?? false;
      });
    }
  }

  Future<void> _verificarLicenciaReal() async {
    try {
      final bool available = await _iap.isAvailable();
      if (!available) return;
      await _iap.restorePurchases();
    } catch (e) {
      debugPrint("Error verificando licencia: $e");
    }
  }

  Future<void> _cargarPrecioReal() async {
    try {
      final bool available = await _iap.isAvailable();
      if (!available) {
        if (mounted) setState(() => _cargandoTienda = false);
        return;
      }

      final ProductDetailsResponse response = await _iap.queryProductDetails(
        _kIds,
      );

      if (response.productDetails.isNotEmpty) {
        for (var p in response.productDetails) {
          _productosDisponibles[p.id] = p;
        }
      }
    } catch (e) {
      debugPrint("Error cargando productos IAP: $e");
    } finally {
      if (mounted) setState(() => _cargandoTienda = false);
    }
  }

  void _listenToPurchaseUpdated(List<PurchaseDetails> purchaseDetailsList) async {
    if (purchaseDetailsList.isEmpty) return;

    for (var purchaseDetails in purchaseDetailsList) {
      if (purchaseDetails.status == PurchaseStatus.purchased ||
          purchaseDetails.status == PurchaseStatus.restored) {
        _activarPremiumEnNube(purchaseDetails);
      }

      if (purchaseDetails.status == PurchaseStatus.error) {
        if (purchaseDetails.error?.code == 'billing_response_result_item_already_owned') {
          _iap.restorePurchases();
        } else {
          if (mounted) setState(() => _procesando = false);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text("Error: ${purchaseDetails.error?.message}")),
          );
        }
      }

      if (purchaseDetails.pendingCompletePurchase) {
        await _iap.completePurchase(purchaseDetails);
      }
    }
  }

  Future<void> _activarPremiumEnNube(PurchaseDetails purchase) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    setState(() => _procesando = true);

    try {
      final db = FirebaseFirestore.instance;
      String idTransaccion = purchase.purchaseID ?? purchase.verificationData.serverVerificationData;

      // 1. Validar si el recibo ya existe en otro usuario o si está reembolsado
      DocumentSnapshot validacion = await db.collection('compras_realizadas').doc(idTransaccion).get();
      if (validacion.exists) {
        Map<String, dynamic> data = validacion.data() as Map<String, dynamic>;
        
        // 🔥 VALIDACIÓN 1: ¿Está reembolsada definitivamente?
        if (data['estado'] == 'reembolsada') {
          if (!mounted) return; 
          setState(() => _procesando = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text("Pago Inválido: Esta compra fue reembolsada y no puede usarse."),
              backgroundColor: Colors.red, 
            )
          );
          return;
        }

        // 🔥 VALIDACIÓN 2: ¿Es de otro usuario? 
        if (data['owner_uid'] != user.uid) {
          setState(() => _procesando = false);
          _mostrarErrorSeguridad(data['email'] ?? "otro correo");
          return; 
        }
      }

      await db.collection('compras_realizadas').doc(idTransaccion).set({
        'owner_uid': user.uid,
        'email': user.email,
        'fecha': DateTime.now().toIso8601String(),
        'platform': 'android',
        'estado': 'completada', 
      }, SetOptions(merge: true));

      bool esDePorVida = purchase.productID == idDePorVida;
      DateTime? fechaVencimiento;

      if (!esDePorVida) {
        DateTime ahora = DateTime.now();
        if (purchase.productID == idMensual) {
          fechaVencimiento = ahora.add(const Duration(days: 32));
        } else if (purchase.productID == idTrimestral) {
          fechaVencimiento = ahora.add(const Duration(days: 93));
        } else if (purchase.productID == idAnual) {
          fechaVencimiento = ahora.add(const Duration(days: 367));
        }
      }

      await db.collection('usuarios').doc(user.uid).set({
        'es_premium': true,
        'es_de_por_vida': esDePorVida,
        'plan_id': purchase.productID,
        'fecha_pago': DateTime.now().toIso8601String(),
        'fecha_vencimiento': fechaVencimiento?.toIso8601String(),
        'order_id': idTransaccion,
        'motivo_degradacion': FieldValue.delete(),
      }, SetOptions(merge: true));

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('es_premium', true);
      await prefs.setBool('es_de_por_vida', esDePorVida);
      await prefs.setString('plan_id', purchase.productID);
      if (fechaVencimiento != null) {
        await prefs.setString(
          'fecha_vencimiento_premium',
          fechaVencimiento.toIso8601String(),
        );
      } else {
        await prefs.remove('fecha_vencimiento_premium');
      }
      await prefs.setString('order_id', idTransaccion);
      await prefs.setBool("descarga_completa_${user.uid}", true);

      // 🚀 MIGRACIÓN COMPLETA DE DATOS LOCALES A LA NUBE AL ACTIVAR PREMIUM
      await ServicioNube.sincronizarBaseDatosHaciaNube(); // A Firestore
      await ServicioNube.respaldarDatosPrivadosRTDB();      // A Realtime DB (Privado)
      await ServicioNube.compilarYSubirCatalogoRTDB();     // A Realtime DB (Catálogo Web)
      await ServicioNube.migrarTodoACloudinary();         // Fotos locales a Cloudinary

      if (mounted) {
        setState(() {
          _yaEsPro = true;
          _procesando = false;
        });
        _mostrarDialogoExito();
      }

    } catch (e) {
      if (mounted) {
        setState(() => _procesando = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text("Error activación: $e")));
      }
    }
  }

  Future<void> _comprarNivelPro() async {
    final prod = _productosDisponibles[_planSeleccionado];
    if (prod == null) return;

    setState(() => _procesando = true);
    try {
      final PurchaseParam purchaseParam = PurchaseParam(productDetails: prod);
      // buyNonConsumable procesa tanto suscripciones como compras únicas de por vida
      await _iap.buyNonConsumable(purchaseParam: purchaseParam);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("$e"), backgroundColor: Colors.red),
        );
        setState(() => _procesando = false);
      }
    }
  }

  // 🔄 RESTAURACIÓN MANUAL PARA REQUISITO DE GOOGLE Y APPLE
  Future<void> _restaurarComprasManual() async {
    setState(() => _procesando = true);
    try {
      await _iap.restorePurchases();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("🔎 Verificando compras anteriores en tu cuenta de Google..."))
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Error al restaurar: $e"), backgroundColor: Colors.red)
        );
      }
    } finally {
      if (mounted) setState(() => _procesando = false);
    }
  }

  void _mostrarDialogoExito() {
    showDialog(context: context, barrierDismissible: false, builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1B263B),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: const BorderSide(color: Colors.amberAccent)),
        title: const Icon(Icons.verified_user, color: Colors.greenAccent, size: 60),
        content: const Text("¡BIENVENIDO AL NIVEL PRO! 👑\nTu inventario y catálogo web se han sincronizado con la nube.", textAlign: TextAlign.center, style: TextStyle(color: Colors.white)),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.amberAccent),
            onPressed: () => Navigator.of(ctx).popUntil((route) => route.isFirst), 
            child: const Text("EMPEZAR", style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold))
          )
        ],
    ));
  }

  void _mostrarErrorSeguridad(String emailVinculado) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1B263B),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Icon(Icons.lock_person, color: Colors.orangeAccent, size: 50),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text("PAGO YA VINCULADO", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            Text("Esta compra ya está asociada a la cuenta:\n\n$emailVinculado", 
              textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13)),
          ],
        ),
        actions: [ TextButton(onPressed: () => Navigator.pop(ctx), child: const Text("ENTENDIDO")) ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0A0E21),
      body: Stack(
        children: [
          _buildFondoDecorativo(),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(30),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.07), 
                      borderRadius: BorderRadius.circular(30), 
                      border: Border.all(color: Colors.amberAccent.withOpacity(0.3))
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.workspace_premium_rounded, size: 70, color: Colors.amberAccent),
                        const Text("BOXI NIVEL PRO", style: TextStyle(color: Colors.amberAccent, fontSize: 28, fontWeight: FontWeight.w900)),
                        
                        // 👑 AVISO SI YA ES PRO
                        if (_yaEsPro) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.amberAccent.withOpacity(0.15),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: Colors.amberAccent),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.verified, color: Colors.amberAccent, size: 18),
                                SizedBox(width: 8),
                                Text("¡YA ERES USUARIO PRO! 👑", style: TextStyle(color: Colors.amberAccent, fontWeight: FontWeight.bold, fontSize: 12)),
                              ],
                            ),
                          ),
                        ],

                        const SizedBox(height: 20),
                        _tablaComparativa(),
                        const SizedBox(height: 20),
                        const Text(
                          "ELIGE TU PLAN PRO",
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 1.2,
                          ),
                        ),
                        const SizedBox(height: 12),
                        if (_cargandoTienda)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 20),
                            child: CircularProgressIndicator(
                              color: Colors.amberAccent,
                              strokeWidth: 2,
                            ),
                          )
                        else ...[
                          _opcionPlan(
                            idMensual,
                            "1 Mes",
                            "\$12.990",
                            "Renovación mensual",
                          ),
                          _opcionPlan(
                            idTrimestral,
                            "3 Meses",
                            "\$34.990",
                            "Ahorra 10% trimestral",
                          ),
                          _opcionPlan(
                            idAnual,
                            "1 Año",
                            "\$119.990",
                            "Ahorra 23% anual",
                          ),
                          _opcionPlan(
                            idDePorVida,
                            "De Por Vida 👑",
                            "\$349.000",
                            "Pago único para siempre",
                            destacado: true,
                          ),
                        ],
                        const SizedBox(height: 15),
                        if (_procesando) 
                          const Column(
                            children: [
                              CircularProgressIndicator(color: Colors.amberAccent),
                              SizedBox(height: 10),
                              Text("Sincronizando con la nube...", style: TextStyle(color: Colors.amberAccent, fontSize: 12))
                            ],
                          )
                        else Column(
                          children: [
                            if (!_yaEsPro) ...[
                                ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor:
                                        _productosDisponibles.containsKey(
                                          _planSeleccionado,
                                        )
                                        ? Colors.amberAccent
                                        : Colors.grey,
                                    minimumSize: const Size(
                                      double.infinity,
                                      60,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(15),
                                    ),
                                  ),
                                  onPressed:
                                      _productosDisponibles.containsKey(
                                        _planSeleccionado,
                                      )
                                      ? _comprarNivelPro
                                      : null,
                                  child: const Text(
                                    "OBTENER NIVEL PRO 👑",
                                    style: TextStyle(
                                      fontWeight: FontWeight.w900,
                                      fontSize: 18,
                                      color: Colors.black,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 12),
                              ],
                            
                            // 🔄 BOTÓN DE RESTAURAR COMPRAS OBLIGATORIO
                            TextButton.icon(
                              onPressed: _restaurarComprasManual,
                              icon: const Icon(Icons.restore, color: Colors.amberAccent, size: 16),
                              label: const Text("Restaurar Compras Anteriores", style: TextStyle(color: Colors.amberAccent, fontSize: 12, fontWeight: FontWeight.bold)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextButton(onPressed: () => Navigator.pop(context), child: const Text("Cerrar", style: TextStyle(color: Colors.white38)))
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tablaComparativa() {
    return Container(
      decoration: BoxDecoration(color: Colors.black.withOpacity(0.3), borderRadius: BorderRadius.circular(15)),
      child: Column(
        children: [
          _filaHeader(),
          _filaDato("Límite Productos", "Hasta 50", "Ilimitados"),
          _filaDato("Publicidad", "Con Anuncios", "Sin Anuncios"),
          _filaDato("Tarjetas de Fidelidad", "❌", "✅"),
          _filaDato("Fotos HD en Nube", "❌", "✅ (Cloudinary)"),
          _filaDato("Sincronización Nube", "❌", "✅ Realtime"),
          _filaDato("Multi-dispositivo", "❌", "✅"),
          _filaDato("Catálogo Web", "❌", "✅"),
          _filaDato("Respaldo Automático", "Manual", "✅"),
          _filaDato("Reportes PDF", "Mensual", "Personalizado"),
          _filaDato("Logo en Facturas", "❌", "✅"),
        ],
      ),
    );
  }

  Widget _filaHeader() {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.05), borderRadius: const BorderRadius.vertical(top: Radius.circular(15))),
      child: const Row(
        children: [
          Expanded(flex: 3, child: Text("Característica", style: TextStyle(color: Colors.white70, fontWeight: FontWeight.bold, fontSize: 11))),
          Expanded(flex: 2, child: Text("GRATIS", textAlign: TextAlign.center, style: TextStyle(color: Colors.white70, fontWeight: FontWeight.bold, fontSize: 11))),
          Expanded(flex: 2, child: Text("PRO", textAlign: TextAlign.center, style: TextStyle(color: Colors.amberAccent, fontWeight: FontWeight.bold, fontSize: 11))),
        ],
      ),
    );
  }

  Widget _filaDato(String feature, String free, String pro) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
      decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Colors.white10, width: 0.5))),
      child: Row(
        children: [
          Expanded(flex: 3, child: Text(feature, style: const TextStyle(color: Colors.white, fontSize: 10.5))),
          Expanded(flex: 2, child: Text(free, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white38, fontSize: 10.5))),
          Expanded(flex: 2, child: Text(pro, textAlign: TextAlign.center, style: const TextStyle(color: Colors.amberAccent, fontWeight: FontWeight.bold, fontSize: 10.5))),
        ],
      ),
    );
  }

  Widget _buildFondoDecorativo() => Container(decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFF0D1B2A), Color(0xFF1B263B)], begin: Alignment.topLeft, end: Alignment.bottomRight)));
  Widget _opcionPlan(
    String id,
    String titulo,
    String precioFallback,
    String subtitulo, {
    bool destacado = false,
  }) {
    bool seleccionado = _planSeleccionado == id;
    String precio = _productosDisponibles[id]?.price ?? precioFallback;

    return GestureDetector(
      onTap: () => setState(() => _planSeleccionado = id),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: seleccionado
              ? (destacado
                    ? Colors.amber.withOpacity(0.2)
                    : Colors.cyanAccent.withOpacity(0.15))
              : Colors.black.withOpacity(0.25),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: seleccionado
                ? (destacado ? Colors.amberAccent : Colors.cyanAccent)
                : (destacado
                      ? Colors.amberAccent.withOpacity(0.4)
                      : Colors.white10),
            width: seleccionado ? 2 : 1,
          ),
        ),
        child: Row(
          children: [
            Icon(
              seleccionado
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off,
              color: seleccionado
                  ? (destacado ? Colors.amberAccent : Colors.cyanAccent)
                  : Colors.white38,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    titulo,
                    style: TextStyle(
                      color: destacado ? Colors.amberAccent : Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                  Text(
                    subtitulo,
                    style: const TextStyle(color: Colors.white54, fontSize: 10),
                  ),
                ],
              ),
            ),
            Text(
              precio,
              style: TextStyle(
                color: destacado ? Colors.amberAccent : Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 15,
              ),
            ),
          ],
        ),
      ),
    );
  }
}