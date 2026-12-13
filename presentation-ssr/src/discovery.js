// Descubrimiento del lado del cliente (docs/p4/service-discovery.md): pregunta a bololo_registry
// por las instancias sanas de un servicio y las reparte por turnos.
//
// Si el registro no responde o vuelve vacío tras un reinicio, sigue con la última lista conocida;
// si nunca hubo una, usa la dirección de respaldo (el DNS de Docker).
function createDiscovery({ registryUrl, service, fallbackUrl, ttlMs = 2000, timeoutMs = 300, fetchImpl = fetch }) {
  let instances = [];
  let expiresAt = 0;
  let refreshing = null;
  let turn = 0;

  async function refresh() {
    try {
      const response = await fetchImpl(`${registryUrl}/v1/health/service/${service}?passing=true`, {
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (!response.ok) return;
      const found = (await response.json()).map((entry) => `http://${entry.Service.Address}:${entry.Service.Port}`);
      if (found.length > 0) instances = found;
    } catch {
      // El registro no responde: se conserva la última lista conocida.
    } finally {
      expiresAt = Date.now() + ttlMs;
    }
  }

  // Instancias en el orden en que conviene intentarlas; la primera rota en cada llamada.
  return async function resolve() {
    if (!registryUrl) return [fallbackUrl];
    if (Date.now() >= expiresAt) {
      refreshing ??= refresh().finally(() => { refreshing = null; });
      await refreshing;
    }
    if (instances.length === 0) return [fallbackUrl];
    const start = turn++ % instances.length;
    return [...instances.slice(start), ...instances.slice(0, start)];
  };
}

module.exports = { createDiscovery };
