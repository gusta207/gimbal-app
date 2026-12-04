# Gimbal App 0.1

App próprio para o gimbal M01 (protocolo do Gimbal Show, fabricante Honji).

## O que faz
- Conecta sozinho no gimbal (lembra dele nas próximas vezes)
- Câmera com gravação (vídeos vão para a Galeria, álbum "Gimbal")
- Joystick na tela para mover o gimbal
- Seguir rosto com dois perfis: Vlog (suave) e Esporte (rápido)
- Ajustes: inverter direção do giro e da inclinação

## Como gerar o APK
1. Suba esta pasta inteira para um repositório no GitHub (incluindo a pasta `.github`).
2. Abra a aba **Actions** do repositório: a compilação começa sozinha.
3. Quando terminar (bolinha verde), clique na execução e baixe **gimbal-app-apk**.
4. Descompacte e abra o `app-release.apk` no celular.

## Protocolo
- Serviço `ffe0`, escrita `ffe1`, notificações `ffe2`
- Velocidade: `48 06 01 PAN TILT CHK` (128 = parado), CHK = XOR dos bytes 1..4 + PAN
- M01: pacote puro. Outros modelos: prefixo `01 09 <tamanho>`
- O gimbal envia a posição: `84 0b 01 <int16 x3> 00 chk`
