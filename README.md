# Mint Drive 2.2.0

Português · [English](README.en.md)

**O Mint Drive foi criado para aproximar ao máximo, no Linux Mint, a experiência de uso do Google Drive para computador no modo de streaming.** Você abre as pastas no Nemo, baixa os arquivos conforme o uso e acompanha as transferências pelo ícone da bandeja. O painel permite gerenciar várias contas, cada uma com sua própria pasta e cache local.

É um projeto independente, baseado no Rclone e sem vínculo com o Google. A semelhança está no fluxo de trabalho. Para uso offline, o Mint Drive oferece cópias locais independentes. Edições feitas nessas cópias ficam no computador e precisam ser enviadas manualmente se você quiser atualizar a versão na nuvem.

## Capturas de tela

**Painel de contas** com perfis fictícios, status de conexão, cache e fila de envios.

![Painel do Mint Drive com duas contas fictícias](docs/screenshots/painel.png)

**Configurações** de início automático e exibição dos atalhos.

![Configurações do Mint Drive com as opções de início automático e atalhos](docs/screenshots/configuracoes.png)

## 1. Obtenha o instalador

Na página do repositório, escolha **Code → Download ZIP** e extraia o arquivo. Abra a pasta que contém o instalador, clique com o botão direito em um espaço vazio e escolha **Abrir no terminal**. Também é possível baixar só o arquivo `instalar_google_drive_mint.sh` pelo botão de download do GitHub.

Use o Terminal da sessão gráfica do Linux Mint, com internet, navegador e acesso ao APT. O programa precisa de systemd de usuário, Python 3.10 ou superior, GTK 3 e FUSE 3. O instalador reconhece x86-64 e ARM64. Os testes locais foram feitos em x86-64.

## 2. Prepare o acesso ao Google Drive

Você precisa criar um cliente OAuth uma vez. Se já tiver um cliente para computador com a API do Drive ativada, confira os usuários de teste e avance para a instalação.

1. Entre no [Google Cloud](https://console.cloud.google.com/), abra o seletor de projetos, escolha **Novo projeto**, dê um nome e selecione o projeto criado. Mantenha o mesmo projeto em todas as etapas.
2. Abra a [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com) e clique em **Ativar**. Se aparecer **Gerenciar**, ela já está ativa.
3. Na [Google Auth Platform](https://console.cloud.google.com/auth/overview), clique em **Vamos começar**. Informe nome do app, e-mail de suporte e contato. Para Gmail pessoal, escolha **Externo**. O modo **Interno** restringe o uso à organização. Revise as políticas e conclua a criação se concordar.
4. Em [Público-alvo](https://console.cloud.google.com/auth/audience), se o app estiver em teste, escolha **Adicionar usuários**, insira cada endereço que vai acessar o Drive, salve e confirme que aparece na tabela. Isso evita o erro 403 de testador ausente.
5. Em [Clientes](https://console.cloud.google.com/auth/clients), escolha **Criar cliente → App para computador**, dê um nome e clique em **Criar**. Baixe o JSON enquanto a janela estiver aberta ou guarde o ID e a chave secreta. Mantenha o arquivo em uma pasta privada fora do repositório e das pastas montadas.

O Mint Drive solicita acesso completo aos arquivos para permitir leitura, edição e exclusão. Confira o aplicativo e as permissões antes de autorizar. Um aplicativo externo em teste pode exigir nova autorização após sete dias. Consulte as [instruções do Rclone](https://rclone.org/drive/#making-your-own-client-id) para publicação, escopos e verificação. Contas institucionais dependem das políticas da organização.

## 3. Instale e conecte a primeira conta

Execute como usuário comum. O comando abaixo seleciona o português. Para inglês, use `--lang en`. Sem essa opção, o instalador usa inglês para localidades em inglês e português para as demais.

```bash
bash instalar_google_drive_mint.sh --lang pt
```

1. Se faltarem pacotes, informe a senha do sistema quando o APT solicitar. O instalador baixa o Rclone 1.76.1, verifica o SHA-256 e testa a montagem com arquivos temporários locais.
2. No menu, pressione **Enter** para aceitar a opção sugerida ou digite **1** para adicionar uma conta. Pressione **Enter** nos campos de nome curto, nome exibido e cache para aceitar os padrões. O nome curto inicia com letra minúscula e aceita letras minúsculas, números, hífen e sublinhado, até 32 caracteres. O cache padrão de 200 GiB por conta cresce conforme o uso.
3. Informe o caminho completo do JSON baixado. Como alternativa, deixe o campo vazio e cole o ID e a chave secreta no terminal. A chave fica oculta enquanto você digita.
4. Quando o Rclone perguntar se deseja usar o navegador local, responda **y**. Se o navegador não abrir, copie o endereço local mostrado pelo terminal e abra-o no mesmo computador. Selecione a conta de teste e revise a autorização. Para **Meu Drive**, responda **n** à pergunta sobre Shared Drive, se aparecer. Para um Drive compartilhado, escolha **y** e selecione a unidade.
5. O assistente verifica a identidade e abre o painel. Confira **Conexão → Verificada** e clique em **Abrir pasta**. Com o nome padrão, a pasta é `~/GoogleDrive/pessoal`. Para testar escrita, crie um arquivo descartável, feche-o, aguarde a fila esvaziar e confira o resultado no Drive pelo navegador.
6. Para outra conta, clique em **Adicionar conta Google**, escolha outro nome curto e reutilize o cliente OAuth pelo número sugerido, se permitido. Autorize a outra conta separadamente.

## Atualização e troca de idioma

Baixe a versão desejada e repita o comando com o mesmo usuário. Antes de sair do indicador, feche os arquivos e espere os envios terminarem. Se o painel antigo ainda estiver em execução, encerre-o e reabra **Mint Drive** pelo menu. Os perfis existentes mantêm os nomes, os caminhos e os caches. Mensagens de terceiros, como as do Rclone, podem permanecer em inglês.

## Uso diário

- Na bandeja, o ícone do Google Drive ganha um selo azul quando há envios em andamento ou na fila.
- **Sair do indicador e desmontar unidades** tenta desmontar todas as contas com segurança. Se houver envios pendentes ou arquivos em uso, o indicador continua aberto indicando quais contas precisam de atenção.
- **Editar nome da unidade** altera o nome no painel e no atalho gerenciado. O caminho da montagem usa o identificador curto original.
- Ao iniciar, o Mint Drive monta as contas configuradas que estiverem paradas e verifica a conexão com o Google em segundo plano.
- Em **Configurações**, escolha se o painel inicia ao entrar na sessão e se os atalhos do Drive aparecem na área de trabalho. Cada montagem também tem seu próprio serviço de usuário. Para impedir a montagem no login, desative o início do painel e o serviço correspondente.
- Arquivos abertos são baixados conforme o uso. As gravações passam pelo cache e podem ficar na fila após fechar o arquivo. Antes de desmontar ou desligar, confira as transferências. Use **Desmontar com segurança**.
- Para uso offline, use **Baixar cópia local**. As edições feitas nessa cópia ficam no computador. Documentos nativos do Google na montagem aparecem como links para abrir no navegador.

Excluir um arquivo da unidade montada também afeta a nuvem. Antes de encerrar a sessão, confira **Atividade recente** e aguarde a conclusão dos envios.

## Solução de problemas

| Sintoma | O que verificar |
|---|---|
| Erro 403 ou aplicativo em teste | Adicione a conta exata em **Usuários de teste** e reinicie a autorização. Contas institucionais podem estar sujeitas a bloqueios do administrador. |
| A autorização expirou | Apps externos em modo de teste podem ter autorizações que expiram após sete dias. Use **Reconectar conta** com a mesma conta Google. |
| Falha no teste de FUSE | Rode o instalador no Terminal da sessão gráfica do Mint. Confira se o FUSE 3 está disponível e se a sessão tem permissão para montar. |
| Unidade não abre | Confira o status no painel e use **Iniciar montagem** e **Diagnóstico**. Se houver envios pendentes, mantenha o cache. |

O guia completo é instalado junto com o aplicativo. Para consultar o guia e os fontes sem instalar, extraia-os para uma pasta nova:

```bash
bash instalar_google_drive_mint.sh --lang pt --extract mint-drive-fontes
```

Para abrir novamente o assistente pelo terminal, execute `python3 ~/.local/share/mint-drive/mint_drive.py manage`. O guia instalado fica em `~/.local/share/mint-drive/LEIA-ME_Mint_Drive.md`. Para desativar o serviço de uma unidade já desmontada, use `systemctl --user disable mint-drive@pessoal.service`, substituindo `pessoal` pelo nome curto. Para reativar, troque `disable` por `enable`.

## Privacidade

Os perfis e tokens ficam em `~/.config/mint-drive/`. Não envie ao Git arquivos de configuração da conta, caches, pastas montadas, arquivos JSON de credenciais, segredos OAuth ou relatórios sem revisão. O diagnóstico pode conter nomes e caminhos de arquivos.

## Desenvolvimento

O Mint Drive foi desenvolvido com a ajuda do GPT-6.2 Sol.
