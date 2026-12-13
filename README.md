# Mint Drive 2.1.0

**O Mint Drive foi criado para aproximar ao máximo, no Linux Mint, a experiência de uso do Google Drive para computador no modo de streaming.** Você abre as pastas no Nemo, baixa os arquivos conforme o uso e acompanha as transferências pelo ícone da bandeja. O painel permite gerenciar várias contas, cada uma com sua própria pasta e cache local.

É um projeto independente, baseado no Rclone e sem vínculo com o Google. A semelhança está no fluxo de trabalho. Para uso offline, o Mint Drive oferece cópias locais independentes. Edições feitas nessas cópias ficam no computador e precisam ser enviadas manualmente se você quiser atualizar a versão na nuvem.

## Capturas de tela

**Painel de contas** com perfis fictícios, status de conexão, cache e fila de envios.

![Painel do Mint Drive com duas contas fictícias](docs/screenshots/painel.png)

**Configurações** de início automático e exibição dos atalhos.

![Configurações do Mint Drive com as opções de início automático e atalhos](docs/screenshots/configuracoes.png)

## 1. Instale no Linux Mint

Use uma sessão gráfica do Mint com systemd de usuário. O instalador oferece suporte a x86-64 e ARM64 e precisa de internet, Python 3.10 ou posterior, GTK 3 e FUSE 3. Abra o Terminal na pasta do repositório e rode como seu usuário normal:

```bash
bash instalar_google_drive_mint.sh
```

O script solicita privilégios via APT se faltarem dependências, verifica o SHA-256 do Rclone 1.76.1 obtido do servidor oficial e testa uma montagem local antes de instalar. Ao terminar, escolha **Adicionar conta** no terminal ou abra **Mint Drive** no menu do Mint.

## 2. Prepare o OAuth no Google Cloud

1. Entre no [Google Cloud Console](https://console.cloud.google.com/) e crie ou selecione um projeto.
2. Selecione o mesmo projeto na página da [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com) e clique em **Ativar**.
3. No [Google Auth Platform](https://console.cloud.google.com/auth/overview), inicie a configuração. Informe um nome de aplicativo, um e-mail de suporte e um e-mail de contato. Escolha **Externo** para contas pessoais. **Interno** está disponível para organizações elegíveis e restringe o uso a elas.
4. Em **Público-alvo → Usuários de teste**, adicione cada conta Google que vai usar o Mint Drive enquanto o app estiver em teste. Consulte o [guia do Rclone](https://rclone.org/drive/#making-your-own-client-id) para configurar o acesso ao Drive e revisar as condições de publicação e verificação.
5. Em **Clientes → Criar cliente**, escolha **App para computador** e dê um nome ao cliente. Copie o **ID do cliente** e a **chave secreta** enquanto a janela estiver aberta. Guarde a chave em local privado.

## 3. Conecte suas contas

1. Clique em **Adicionar conta Google**. Escolha um identificador curto, como `pessoal`, e um nome de exibição. Informe o limite desejado de cache em GiB. O padrão é 200 GiB por conta, sem reserva antecipada.
2. Cole o **Client ID** e o **Client Secret** diretamente no terminal. Quando o Rclone perguntar, use a autenticação no navegador e escolha a conta que deseja montar. Revise a permissão de acesso aos arquivos antes de autorizar.
3. Para o **Meu Drive**, responda **Não** à pergunta sobre Drive compartilhado. Para um Drive compartilhado, selecione a unidade correspondente.
4. O Mint Drive verifica a identidade e inicia a montagem. No painel, use **Abrir pasta** ou navegue para `~/GoogleDrive/pessoal`. Para outra conta, repita o processo com outro identificador. O mesmo cliente OAuth pode atender todas as contas autorizadas no projeto, com tokens e caches separados.

## Uso diário

- Na bandeja, o ícone do Google Drive ganha um selo azul quando há envios em andamento ou na fila.
- **Sair do indicador e desmontar unidades** tenta desmontar todas as contas com segurança. Se houver envios pendentes ou arquivos em uso, o indicador continua aberto indicando quais contas precisam de atenção.
- **Editar nome da unidade** altera o nome no painel e no atalho gerenciado. O caminho da montagem usa o identificador curto original.
- Ao iniciar, o Mint Drive monta as contas configuradas que estiverem paradas e verifica a conexão com o Google em segundo plano.
- Em **Configurações**, escolha se o painel inicia ao entrar na sessão e se os atalhos do Drive aparecem na área de trabalho. Cada montagem também tem seu próprio serviço de usuário. Para impedir a montagem no login, desative o início do painel e o serviço correspondente.
- Arquivos abertos são baixados conforme o uso. As gravações passam pelo cache e podem ficar na fila após fechar o arquivo. Antes de desmontar ou desligar, confira as transferências. Use **Desmontar com segurança**.
- Para uso offline, use **Baixar cópia local**. As edições feitas nessa cópia ficam no computador. Documentos nativos do Google na montagem aparecem como links para abrir no navegador.

## Solução de problemas

| Sintoma | O que verificar |
|---|---|
| Erro 403 ou aplicativo em teste | Adicione a conta exata em **Usuários de teste** e reinicie a autorização. Contas institucionais podem estar sujeitas a bloqueios do administrador. |
| A autorização expirou | Apps externos em modo de teste podem ter autorizações que expiram após sete dias. Use **Reconectar conta** com a mesma conta Google. |
| Falha no teste de FUSE | Rode o instalador no Terminal da sessão gráfica do Mint. Confira se o FUSE 3 está disponível e se a sessão tem permissão para montar. |
| Unidade não abre | Confira o status no painel e use **Iniciar montagem** e **Diagnóstico**. Se houver envios pendentes, mantenha o cache. |

O guia completo é instalado junto com o aplicativo. Para consultar o guia e os fontes sem instalar, extraia-os para uma pasta nova:

```bash
bash instalar_google_drive_mint.sh --extract mint-drive-fontes
```

## Privacidade

Os perfis e tokens ficam em `~/.config/mint-drive/`. Não envie ao Git arquivos de configuração da conta, caches, pastas montadas, arquivos JSON de credenciais, segredos OAuth ou relatórios sem revisão. O diagnóstico pode conter nomes e caminhos de arquivos.

## Desenvolvimento

O Mint Drive foi desenvolvido com a ajuda do GPT-6.2 Sol.
