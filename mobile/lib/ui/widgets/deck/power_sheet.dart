import 'package:flutter/material.dart';

enum PowerChoice {
  lock('LOCK', 'Bloquear PC', 'Windows volverá a la pantalla de bloqueo.'),
  sleep('SLEEP', 'Suspender', 'El PC entrará en reposo y perderá la conexión.'),
  reboot('REBOOT', 'Reiniciar',
      'Se cerrarán las aplicaciones y Windows se reiniciará.'),
  shutdown('SHUTDOWN', 'Apagar PC',
      'Se cerrarán las aplicaciones y el PC se apagará.');

  const PowerChoice(this.command, this.label, this.consequence);
  final String command;
  final String label;
  final String consequence;
}

class PowerSheet extends StatelessWidget {
  const PowerSheet({super.key, required this.host});
  final String host;

  @override
  Widget build(BuildContext context) => SafeArea(
          child: ListView(
        shrinkWrap: true,
        children: [
          ListTile(title: Text('Energía · $host')),
          for (final choice in PowerChoice.values)
            ListTile(
                title: Text(choice.label),
                subtitle: Text(choice.consequence),
                onTap: () => Navigator.pop(context, choice)),
        ],
      ));
}
