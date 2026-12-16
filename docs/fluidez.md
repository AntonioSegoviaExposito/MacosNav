# Cómo reducir los turnos de MacosNav

El harness mantiene el objetivo, decide qué hacer y pide confirmación cuando corresponda. Swift ejecuta una secuencia finita de acciones explícitas y devuelve qué ocurrió. No hace falta un modelo adicional, una clave de API ni un proceso que grabe el escritorio continuamente.

## Problemas y respuestas en la versión 1.2

| Problema observado | Qué hace MacosNav | Qué debe comprobar el agente |
|---|---|---|
| Abre una URL en la ventana equivocada | `macos_open` entrega la URL HTTP(S) a un navegador registrado mediante NSWorkspace. `macos_type` requiere `url_as_text: true` para escribir una URL sola. | La página se ha cargado y corresponde al destino. La aceptación por macOS solo confirma el envío. |
| Se queda en la primera pantalla | `macos_review` inspecciona la vista inicial y hace hasta seis desplazamientos por defecto. Indica la posición inicial si AX la expone, el motivo de parada y los límites de lectura. | Si queda contenido anterior, puede leer hacia arriba. Si se alcanza el límite, puede continuar desde la última vista. |
| Omite pestañas, enlaces o paneles | El informe enumera candidatos de navegación detectados por Accesibilidad y la vista donde aparecieron. Se pueden indicar coordenadas para un panel concreto. | Elegir las secciones pertinentes y revisar cada una. El servidor no abre enlaces ni ejecuta botones indiscriminadamente. |
| Se equivoca de ventana o monitor | Se conserva el identificador del monitor, proceso y ventana aunque caduquen los IDs de los elementos. El teclado comprueba el foco si hay un destino previo. | Al cambiar de ventana intencionadamente, inspeccionar el destino nuevo. Varias pestañas pueden compartir la misma ventana. |
| Se pierde al rellenar formularios | `macos_run` agrupa hasta 12 pasos, comprueba el valor de cada campo escrito y permite `fill_focused` tras Tab. Rechaza repetir la escritura sobre el campo anterior en ese modo. | Que el orden de tabulación corresponda al formulario y la aplicación haya aceptado los datos. |
| Piensa entre cada scroll o repite clics | La búsqueda y la revisión ejecutan bucles locales acotados. El MCP devuelve texto agrupado, controles y señales de progreso. | Un estancamiento también puede indicar que el cursor está sobre otro panel. Inspeccionarlo antes de seguir. |
| Parpadea o envía imágenes innecesarias | Se mantiene el borde de seguridad sin pulsación continua, se reutiliza su socket y se captura en memoria. Las revisiones no generan JPEG. | Pedir una imagen para resolver dudas visuales o contenido que Vision haya omitido. |
| Mezcla binarios de distintas versiones | El cliente obtiene la pareja Swift de su misma versión, con suma SHA-256, sin consultar la API de releases. | Reiniciar una sesión que aún mantenga un servidor anterior si se quiere usar la versión nueva. |

El MCP decide cómo ejecutar cada operación y qué evidencia devolver. El agente conserva la decisión de continuar. Una parada por dos vistas sin cambios no demuestra que se haya llegado al final. El reconocimiento puede omitir texto, y la deduplicación de cabeceras y filas solapadas es aproximada.

## Dónde se perdía tiempo

En la revisión inicial `07aeb77`, cada llamada gráfica ejecutaba un proceso para consultar el HUD y otro para la acción. Swift ya comprobaba el HUD por socket. Un formulario con tres campos podía requerir seis turnos para clicar y escribir, más los turnos de inspección. La escritura normal a 220 palabras por minuto añade unos 80 ms por carácter según las pausas del código. La latencia de cada decisión del modelo se suma a todo eso.

La captura recorría `screencapture`, un PNG temporal, Vision, una búsqueda parcial de iconos y un JPEG anotado. Pedir solo texto ahorraba el envío del JPEG, pero seguía generándolo. La búsqueda ya admitía varios desplazamientos en una llamada. En cada uno movía el cursor, enviaba ocho eventos, esperaba 500 ms y reconstruía la imagen, incluso al llegar al final.

La ventana se elegía por superficie. El control del teclado podía estar en un diálogo más pequeño. Todas las sesiones compartían el mismo JSON de elementos y la misma ruta de previsualización. Un ID podía corresponder a otra captura.

## Qué aportó cada proyecto

| Código revisado | Idea aplicada en MacosNav | Límite |
|---|---|---|
| [Freefall · Executor.swift](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/app/Sources/FreefallClient/Executor.swift) y [Capture.swift](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/app/Sources/FreefallClient/Capture.swift) | Operar sobre el control AX y vincular el trabajo a un proceso y una ventana. | Se exige primer plano. El modo en segundo plano necesitaría garantías adicionales sobre qué app recibe cada evento. |
| [localdive · ax.py](https://github.com/EschatiaLabs/localdive/blob/004045d22135119513cca7663e5fa15ba8a61bc2/src/localdive/a11y/ax.py) | Limitar el recorrido de Accesibilidad y devolver rol, etiqueta, foco y disponibilidad. | Se prescinde de Ollama y del modelo de localización. Si el árbol queda incompleto, se evita elegir entre posibles duplicados. |
| [Opensky · mac.js](https://github.com/saadkamal/opensky/blob/ad73c90942dae8d9824d305c5bed1b27b76e501a/app/controls/mac.js) y [guard.js](https://github.com/saadkamal/opensky/blob/ad73c90942dae8d9824d305c5bed1b27b76e501a/app/controls/guard.js) | Leer varios atributos AX por petición y volver a comprobar la ventana antes de actuar. | Cambiar de pestaña dentro de la misma ventana puede conservar su identidad. Cada etiqueta se resuelve de nuevo. |
| [Altitude · Agent.swift](https://github.com/carbongotfound/altitude/blob/ebfea04d604b479f571d7184971b23e68db9ba8f/Sources/AltitudeCore/Agent.swift) y [Screen.swift](https://github.com/carbongotfound/altitude/blob/ebfea04d604b479f571d7184971b23e68db9ba8f/Sources/AltitudeCore/Screen.swift) | Agrupar acciones conocidas y obtener imágenes directamente con ScreenCaptureKit. | Swift valida el lote completo antes de iniciar la primera acción. El harness sigue controlando la generación. |
| [Opendive · session.ts](https://github.com/BOT-HARI-01/opendive/blob/a99da0f830ac98b985b03bf4a83eeaab22f69cf5/src/core/session.ts) | Observar después de actuar y cortar repeticiones sin progreso. | En búsquedas se comparan textos y posiciones tras el scroll. Un contenido animado puede variar aunque se haya llegado al final, por lo que se mantiene un máximo. |

## Flujo recomendado

1. Con la app en primer plano, pedir `macos_run` con su nombre exacto y `steps: []`. Si ya se conocen los controles, se puede empezar directamente con acciones.
2. Usar el `wid` devuelto como `window_id`. Agrupar los pasos conocidos. Para tres campos etiquetados, las tres escrituras, sus comprobaciones y la lectura final caben en una llamada. Cada campo se reemplaza mediante AX y se relee. Esta comprobación se refiere al valor del control en ese instante. El sitio puede validarlo después.
3. Usar `wait_for` si se espera un nuevo control. Si hace falta texto libre más abajo, usar `macos_find` con `app`, `scroll: true` y un máximo de intentos. Se detiene tras dos desplazamientos consecutivos con los mismos elementos no vacíos en posiciones casi idénticas.
4. Si la app dibuja controles sin etiquetas, pasar a `macos_shot` con `include_image: false` o pedir imagen para inspección visual. El modo `fast_ocr: true` es opcional. Para buscar solo controles AX se pueden desactivar tanto el OCR como la imagen.
5. Tras una interrupción, inspeccionar el estado antes de repetir. Un fallo de verificación puede ocurrir después de que una app haya aceptado la entrada. Cerrar el HUD con `macos_hud_stop`.

El aislamiento de capturas y la cola de acciones corresponden a cada proceso MCP. El ratón, el teclado y el HUD se comparten en macOS. Evita usar dos agentes simultáneamente. Un clic por coordenadas no identifica por sí solo el contenido de una página. Si no hay un destino previo, el teclado usa la ventana activa.

## Medición y siguiente decisión

`make benchmark` genera una página de 2880 × 1800 con 24 filas. En una ejecución con cinco muestras tras calentar Vision, la mediana fue 102,5 ms para el OCR predeterminado con reintento, 44,0 ms para el rápido y 3,2 ms para crear el JPEG anotado a 860 px. Ambos recorridos devolvieron 24 regiones. Antes del reintento, el modo preciso devolvió cero en esa página. La prueba mide etapas aisladas y no evalúa precisión general, captura real, tiempo del modelo ni latencia total.

Para medir el flujo completo, comparar la misma tarea con el mismo harness y modelo en una ventana de prueba, sin enviar datos. Registrar tiempo total, llamadas MCP, campos correctos, detenciones y cambios de foco. Repetir con dos ventanas de distinto tamaño, un cambio de foco entre pasos, una etiqueta duplicada y una búsqueda al final de la página. Probar también Esc dos veces durante una espera. Estas comprobaciones gráficas están pendientes en una sesión con permisos.

El transporte MCP ya usa stdio. El lote viaja por stdin a un único proceso Swift y el HUD conserva su socket Unix. Un proceso Swift persistente podría amortizar el arranque de Vision entre llamadas. Conviene medir primero ese coste frente al tiempo que tarda el harness en decidir. Un modelo local solo tendría sentido si una prueba comparable demuestra una mejora suficiente en tareas completadas, latencia y memoria frente al recorrido AX y Vision.
