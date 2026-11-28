# Gestor R4 — roteiro de homologação multi-família

## Estado
- [ ] Backup do banco e do Storage realizado.
- [ ] Migração `20261128_multi_family_foundation.sql` revisada e aplicada em ambiente de homologação.
- [ ] Migração `20261128_audit_trail.sql` revisada e aplicada em ambiente de homologação.
- [ ] Migração `20261128_family_membership_hardening.sql` revisada e aplicada em ambiente de homologação.
- [ ] Diagnóstico `supabase/validation/20261128_post_migration_diagnostics.sql` executado e analisado.

## Contas de teste
Criar duas contas de teste independentes:
- **Conta A**: membro somente da Família A.
- **Conta B**: membro somente da Família B.
- Opcional: Conta C convidada para Família A com papel `viewer`.

Não utilizar contas reais de terceiros para este teste.

## Isolamento entre famílias
1. Criar uma lista e alguns produtos na Família A.
2. Criar uma lista e alguns produtos na Família B.
3. Entrar como Conta A e confirmar que só aparecem listas e dados da Família A.
4. Entrar como Conta B e confirmar que só aparecem listas e dados da Família B.
5. Tentar consultar diretamente, pelo cliente Supabase, o ID de uma lista da outra família. A consulta deve retornar zero linhas ou erro de autorização, sem revelar dados.
6. Tentar inserir/alterar/excluir um item usando o ID de uma lista da outra família. A operação deve ser negada.

## Papéis
- `owner`, `admin` e `editor`: podem criar e alterar dados operacionais.
- `member` e `viewer`: leitura apenas conforme a política atual.
- Somente `owner` e `admin`: podem ler a trilha de auditoria e gerenciar vínculos de membros.
- Confirmar que um usuário sem vínculo não consegue consultar famílias, listas, ofertas, compras, pagamentos ou auditoria.
- Confirmar que `admin` consegue incluir `editor`, `member` e `viewer`, mas não consegue conceder `admin` ou `owner`.
- Confirmar que `admin` não consegue alterar/remover `owner` ou `admin`, nem elevar o próprio papel.
- Confirmar que somente `owner` consegue conceder papel `admin`.
- Confirmar que nenhum usuário consegue remover ou rebaixar o último `owner`.
- Confirmar que não é possível alterar `family_id` ou `user_id` de um vínculo existente.
- Confirmar que o criador da família recebe o primeiro papel `owner` automaticamente.

## Auditoria
1. Criar uma lista, incluir produto, registrar oferta, compra e pagamento.
2. Alterar cada registro e conferir eventos `INSERT` e `UPDATE`.
3. Excluir diretamente um produto e conferir evento `DELETE`.
4. Excluir uma lista com produtos vinculados e confirmar que a exclusão não falha. A exclusão em cascata fica representada pelo evento do registro-pai; os eventos internos da cascata são intencionalmente ignorados para evitar referências a pais já removidos.
5. Conferir se `actor_id`, `family_id`, `entity_table` e `entity_id` estão corretos.
6. Confirmar que usuário `viewer` e usuário de outra família não conseguem ler `audit_events`.

## Regressão funcional
- [ ] Login e logout.
- [ ] Criar lista manual.
- [ ] Criar listas a partir de múltiplos arquivos.
- [ ] Agrupar listas importadas em uma única compra.
- [ ] Abrir lista e visualizar produtos.
- [ ] Adicionar, editar e remover produtos.
- [ ] Trocar de família e validar recarga dos dados.
- [ ] Confirmar que a versão principal `index.html` continua inalterada.

## Critério de liberação
Não publicar como versão principal enquanto qualquer teste de isolamento, papel, auditoria ou regressão estiver falhando. A execução no SQL Editor como usuário administrador não comprova o funcionamento de RLS: os testes de acesso precisam ser feitos com sessões autenticadas das contas A, B e C.
