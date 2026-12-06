/*
===============================================================================
TECHPARTS CO. INTELLIGENCE SYSTEM
Actividad: Arquitectura y Automatización – El Motor de Inteligencia de Inventarios

Motor objetivo: MySQL 8.0+
Base de datos de origen: techparts_co
Backup oficial:
https://github.com/Kodigo-academic/sql_backup_TechParts

INSTRUCCIONES:
1. Descargar y restaurar primero techparts_backup.sql desde el repositorio.
2. Verificar que la base de datos techparts_co esté creada.
3. Abrir este archivo y ejecutarlo en MySQL Workbench.
4. Ejecutar por secciones si se desea revisar cada resultado.

IMPORTANTE:
- Este archivo NO vuelve a crear ni modifica la estructura original del backup.
- Se utilizan los nombres reales de tablas y columnas del respaldo.
- MySQL no implementa FULL OUTER JOIN de forma nativa. En la Parte 1 se
  reproduce su comportamiento mediante LEFT JOIN + UNION ALL.
- El trigger descuenta existencias al insertar cada línea de detalle de pedido.
  Se considera que insertar detalle_pedidos representa registrar una venta.
===============================================================================
*/

USE techparts_co;

/*=============================================================================
PARTE 1. EL GRAN ROMPECABEZAS
Historial que integra Clientes, Pedidos, Detalles, Productos y Categorías.

El primer bloque conserva a todos los clientes, incluso quienes nunca han
realizado pedidos. El segundo bloque agrega productos que nunca han tenido
rotación. La combinación reproduce el propósito de un FULL OUTER JOIN entre
el conjunto de clientes/historial y el catálogo de productos.
=============================================================================*/

-- 1A. Historial de compras y clientes sin pedidos.
SELECT
    'CLIENTE / HISTORIAL' AS tipo_registro,
    c.cliente_id,
    CONCAT(c.nombre, ' ', c.apellido) AS cliente,
    c.email,
    p.pedido_id,
    p.fecha_pedido,
    p.estado AS estado_pedido,
    dp.detalle_id,
    pr.producto_id,
    pr.nombre AS producto,
    cat.nombre AS categoria,
    dp.cantidad,
    dp.precio_unitario,
    dp.subtotal
FROM clientes AS c
LEFT JOIN pedidos AS p
    ON p.cliente_id = c.cliente_id
LEFT JOIN detalle_pedidos AS dp
    ON dp.pedido_id = p.pedido_id
LEFT JOIN productos AS pr
    ON pr.producto_id = dp.producto_id
LEFT JOIN categorias AS cat
    ON cat.categoria_id = pr.categoria_id

UNION ALL

-- 1B. Productos que nunca han aparecido en un detalle de pedido.
-- Se muestran también los datos de categoría; los campos del cliente/pedido
-- quedan NULL porque el producto no registra rotación.
SELECT
    'PRODUCTO SIN ROTACIÓN' AS tipo_registro,
    NULL AS cliente_id,
    NULL AS cliente,
    NULL AS email,
    NULL AS pedido_id,
    NULL AS fecha_pedido,
    NULL AS estado_pedido,
    NULL AS detalle_id,
    pr.producto_id,
    pr.nombre AS producto,
    cat.nombre AS categoria,
    NULL AS cantidad,
    NULL AS precio_unitario,
    NULL AS subtotal
FROM productos AS pr
LEFT JOIN detalle_pedidos AS dp
    ON dp.producto_id = pr.producto_id
LEFT JOIN categorias AS cat
    ON cat.categoria_id = pr.categoria_id
WHERE dp.detalle_id IS NULL
ORDER BY cliente_id, pedido_id, producto_id;


-- 1C. Resumen de brechas: clientes sin pedidos y productos sin rotación.
SELECT
    (SELECT COUNT(*)
       FROM clientes c
       LEFT JOIN pedidos pe ON pe.cliente_id = c.cliente_id
      WHERE pe.pedido_id IS NULL) AS clientes_sin_pedidos,
    (SELECT COUNT(*)
       FROM productos pr
       LEFT JOIN detalle_pedidos dp ON dp.producto_id = pr.producto_id
      WHERE dp.detalle_id IS NULL) AS productos_sin_rotacion;


/*=============================================================================
PARTE 2. NAVEGACIÓN JERÁRQUICA CON CTE RECURSIVA

La tabla categorias se referencia a sí misma mediante categoria_padre_id.
La CTE comienza por las categorías raíz y recorre sus descendientes.
El resultado muestra la ruta completa y el nivel de profundidad.
=============================================================================*/

WITH RECURSIVE arbol_categorias AS (
    -- Categorías raíz: no tienen categoría padre.
    SELECT
        categoria_id,
        nombre,
        categoria_padre_id,
        0 AS nivel,
        CAST(nombre AS CHAR(2000)) AS ruta
    FROM categorias
    WHERE categoria_padre_id IS NULL

    UNION ALL

    -- Busca las categorías hijas de cada nodo visitado.
    SELECT
        hija.categoria_id,
        hija.nombre,
        hija.categoria_padre_id,
        padre.nivel + 1 AS nivel,
        CAST(CONCAT(padre.ruta, ' > ', hija.nombre) AS CHAR(2000)) AS ruta
    FROM categorias AS hija
    INNER JOIN arbol_categorias AS padre
        ON hija.categoria_padre_id = padre.categoria_id
)
SELECT
    categoria_id,
    REPEAT('    ', nivel) AS sangria,
    nombre,
    nivel,
    ruta
FROM arbol_categorias
ORDER BY ruta;


-- 2B. Productos con su ruta jerárquica de categoría.
WITH RECURSIVE arbol_categorias AS (
    SELECT
        categoria_id,
        nombre,
        categoria_padre_id,
        CAST(nombre AS CHAR(2000)) AS ruta
    FROM categorias
    WHERE categoria_padre_id IS NULL

    UNION ALL

    SELECT
        hija.categoria_id,
        hija.nombre,
        hija.categoria_padre_id,
        CAST(CONCAT(padre.ruta, ' > ', hija.nombre) AS CHAR(2000)) AS ruta
    FROM categorias hija
    INNER JOIN arbol_categorias padre
        ON hija.categoria_padre_id = padre.categoria_id
)
SELECT
    pr.producto_id,
    pr.nombre AS producto,
    ac.ruta AS jerarquia_categoria
FROM productos pr
INNER JOIN arbol_categorias ac
    ON ac.categoria_id = pr.categoria_id
ORDER BY ac.ruta, pr.nombre;


/*=============================================================================
PARTE 3. LÓGICA DE PROGRAMACIÓN Y AUTOMATIZACIÓN
=============================================================================*/

/*-----------------------------------------------------------------------------
3A. STORED PROCEDURE: resumen_ventas_por_periodo

Recibe fecha inicial y fecha final.
- Resume unidades e ingresos por categoría.
- Incluye categorías sin ventas en el período (total = 0).
- Calcula el promedio de ventas entre todas las categorías.
- Identifica automáticamente categorías por debajo de ese promedio.
La comparación usa una subconsulta sobre el total agregado por categoría.
-----------------------------------------------------------------------------*/

DROP PROCEDURE IF EXISTS resumen_ventas_por_periodo;

DELIMITER $$

CREATE PROCEDURE resumen_ventas_por_periodo(
    IN p_fecha_inicio DATE,
    IN p_fecha_fin DATE
)
BEGIN
    IF p_fecha_inicio IS NULL OR p_fecha_fin IS NULL
       OR p_fecha_inicio > p_fecha_fin THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Indique un rango de fechas válido.';
    END IF;

    WITH ventas_categoria AS (
        SELECT
            c.categoria_id,
            c.nombre AS categoria,
            COALESCE(SUM(CASE WHEN pe.pedido_id IS NOT NULL
                              THEN dp.subtotal ELSE 0 END), 0.00) AS total_ventas,
            COALESCE(SUM(CASE WHEN pe.pedido_id IS NOT NULL
                              THEN dp.cantidad ELSE 0 END), 0) AS unidades_vendidas,
            COUNT(DISTINCT pe.pedido_id) AS pedidos
        FROM categorias c
        LEFT JOIN productos pr
            ON pr.categoria_id = c.categoria_id
        LEFT JOIN detalle_pedidos dp
            ON dp.producto_id = pr.producto_id
        LEFT JOIN pedidos pe
            ON pe.pedido_id = dp.pedido_id
           AND pe.fecha_pedido >= p_fecha_inicio
           AND pe.fecha_pedido < DATE_ADD(p_fecha_fin, INTERVAL 1 DAY)
        GROUP BY c.categoria_id, c.nombre
    ),
    promedio_general AS (
        SELECT AVG(total_ventas) AS promedio_ventas_categoria
        FROM ventas_categoria
    )
    SELECT
        vc.categoria_id,
        vc.categoria,
        vc.unidades_vendidas,
        vc.pedidos,
        vc.total_ventas,
        ROUND(pg.promedio_ventas_categoria, 2) AS promedio_ventas_categoria,
        CASE
            WHEN vc.total_ventas < pg.promedio_ventas_categoria
                THEN 'Bajo rendimiento'
            ELSE 'Rendimiento igual o superior al promedio'
        END AS evaluacion
    FROM ventas_categoria vc
    CROSS JOIN promedio_general pg
    ORDER BY vc.total_ventas ASC, vc.categoria;
END$$

DELIMITER ;

-- Ejemplo de ejecución: modificar las fechas según el período que se desea
-- analizar. El backup contiene pedidos de distintos años.
CALL resumen_ventas_por_periodo('2025-01-01', '2025-12-31');


/*-----------------------------------------------------------------------------
3B. TRIGGER: actualizar inventario después de registrar una línea de venta.

Al insertar una fila en detalle_pedidos:
1. Resta la cantidad vendida al stock_actual del producto.
2. Si el nuevo stock queda por debajo de stock_minimo, crea una solicitud
   en logistica_reabastecimiento.
3. Evita crear varias solicitudes pendientes para el mismo producto.

La cantidad sugerida busca reponer hasta el stock mínimo. Si el producto ya
tiene una solicitud Pendiente, el trigger no duplica la orden.
-----------------------------------------------------------------------------*/

DROP TRIGGER IF EXISTS trg_detalle_pedidos_ai;

DELIMITER $$

CREATE TRIGGER trg_detalle_pedidos_ai
AFTER INSERT ON detalle_pedidos
FOR EACH ROW
BEGIN
    DECLARE v_stock_actual INT;
    DECLARE v_stock_minimo INT;
    DECLARE v_pendiente INT DEFAULT 0;
    DECLARE v_cantidad_reponer INT DEFAULT 0;

    -- Actualiza las existencias usando la cantidad de la nueva línea.
    UPDATE productos
       SET stock_actual = stock_actual - NEW.cantidad
     WHERE producto_id = NEW.producto_id;

    -- Lee el inventario resultante y el umbral configurado.
    SELECT stock_actual, stock_minimo
      INTO v_stock_actual, v_stock_minimo
      FROM productos
     WHERE producto_id = NEW.producto_id;

    -- Solo solicita reposición cuando el stock está por debajo del mínimo.
    IF v_stock_actual < v_stock_minimo THEN

        SELECT COUNT(*)
          INTO v_pendiente
          FROM logistica_reabastecimiento
         WHERE producto_id = NEW.producto_id
           AND estado = 'Pendiente';

        IF v_pendiente = 0 THEN
            SET v_cantidad_reponer = v_stock_minimo - v_stock_actual;

            INSERT INTO logistica_reabastecimiento
                (producto_id, cantidad_solicitada, fecha_solicitud, estado, motivo)
            VALUES
                (
                    NEW.producto_id,
                    v_cantidad_reponer,
                    NOW(),
                    'Pendiente',
                    CONCAT(
                        'Reabastecimiento automático: stock actual ',
                        v_stock_actual,
                        ' por debajo del mínimo ',
                        v_stock_minimo
                    )
                );
        END IF;
    END IF;
END$$

DELIMITER ;


/*=============================================================================
4. PRUEBAS CONTROLADAS DEL TRIGGER

ATENCIÓN:
El bloque de prueba inserta una línea de detalle real en la base restaurada.
Se utiliza una transacción y ROLLBACK para dejar el inventario y la logística
como estaban antes de la prueba.

El producto 848 aparece en el backup con stock bajo el umbral y permite probar
el disparador. Se toma un pedido existente para respetar las llaves foráneas.
Si el producto 848 ya no tiene stock suficiente para la cantidad, la prueba
se cancela sin afectar los datos.
=============================================================================*/

-- Consulta previa del producto de prueba.
SELECT producto_id, nombre, stock_actual, stock_minimo
FROM productos
WHERE producto_id = 848;

-- Verifica el detalle de prueba y el pedido asociado.
SELECT pedido_id
FROM pedidos
ORDER BY pedido_id
LIMIT 1;

-- Prueba transaccional: si el INSERT funciona, el trigger descuenta stock y
-- puede generar la orden. ROLLBACK revierte tanto el detalle como sus efectos.
START TRANSACTION;

-- El detalle_id se genera automáticamente. La cantidad 1 reduce el stock en 1.
-- Se usa un pedido existente y el precio actual del producto.
INSERT INTO detalle_pedidos
    (pedido_id, producto_id, cantidad, precio_unitario, subtotal)
SELECT
    (SELECT MIN(pedido_id) FROM pedidos),
    producto_id,
    1,
    precio,
    precio
FROM productos
WHERE producto_id = 848;

-- Revisar el resultado del trigger dentro de la transacción.
SELECT producto_id, nombre, stock_actual, stock_minimo
FROM productos
WHERE producto_id = 848;

SELECT reabastecimiento_id, producto_id, cantidad_solicitada,
       fecha_solicitud, estado, motivo
FROM logistica_reabastecimiento
WHERE producto_id = 848
ORDER BY reabastecimiento_id DESC;

-- Deshace la prueba para no dejar datos de simulación en el backup.
ROLLBACK;


/*=============================================================================
5. CONSULTAS DE VALIDACIÓN POSTERIOR
=============================================================================*/

-- Productos que actualmente están por debajo del stock mínimo.
SELECT
    producto_id,
    nombre,
    stock_actual,
    stock_minimo,
    (stock_minimo - stock_actual) AS unidades_para_reponer
FROM productos
WHERE stock_actual < stock_minimo
ORDER BY (stock_minimo - stock_actual) DESC;

-- Historial de solicitudes de reabastecimiento.
SELECT
    lr.reabastecimiento_id,
    pr.nombre AS producto,
    lr.cantidad_solicitada,
    lr.fecha_solicitud,
    lr.estado,
    lr.motivo
FROM logistica_reabastecimiento lr
INNER JOIN productos pr
    ON pr.producto_id = lr.producto_id
ORDER BY lr.fecha_solicitud DESC;

-- Fin del desarrollo.

