# Mint Drive

## Atualização do Git

- Use este checkout como referência para o código versionado do Mint Drive. Se uma correção for feita em uma cópia externa ou na instalação local, leve a mesma mudança verificável para este checkout.
- No fim de cada mudança funcional validada, revise o diff, faça commit dos arquivos relacionados à tarefa e envie o commit ao remoto configurado. Confirme que o remoto recebeu o commit e informe o hash no resumo ao usuário.
- Para alterações no instalador, execute `bash -n instalar_google_drive_mint.sh` e valide o comportamento alterado com um teste apropriado. Quando uma alteração também for aplicada localmente, verifique a instalação sem interromper montagens desnecessariamente.
- Mantenha o repositório privado. Antes de cada commit, confira os arquivos preparados e exclua dados pessoais, credenciais OAuth, tokens, configurações de contas, caches e diagnósticos ou capturas com dados reais. Use dados fictícios em exemplos e capturas.
- Se a validação falhar, corrija e teste novamente antes do push. Se o push ficar bloqueado, informe o motivo e o estado do commit local.
