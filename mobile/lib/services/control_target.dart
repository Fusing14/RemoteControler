/// Captura la identidad de la sesión que autorizó un gesto o confirmación.
class ControlTarget {
  const ControlTarget(this.host, this.generation, this.channel);
  final String host;
  final int generation;
  final Object? channel;

  bool matches(
          String activeHost, int activeGeneration, Object? activeChannel) =>
      channel != null &&
      host == activeHost &&
      generation == activeGeneration &&
      identical(channel, activeChannel);
}
