# Gestor R4 — implantação e homologação da V11

## Objetivo
Este roteiro reúne a implantação da arquitetura multi-família, convites, proteção dos papéis e trilha de auditoria. A versão de interface V11 permanece separada da versão principal.

## Estado atual
- [ ] Backup do banco e do Storage concluído.
- [ ] Pacote SQL revisado e executado em homologação.
- [ ] Diagnóstico pós-implantação executado e analisado.
- [ ] Testes de isolamento entre famílias aprovados.
- [ ] Testes de papéis e convites aprovados.
- [ ] Testes de auditoria aprovados.
- [ ] Regressão funcional aprovada.
- [ ] Publicação da V11 autorizada.

**Importante:** os arquivos estão no GitHub, mas não foram executados no projeto Supabase. Nenhuma migração ou implantação de banco foi realizada por este roteiro.

## Arquivos

- Pacote consolidado: `supabase/deploy/20261128_gestor_r4_v11.sql`
- Migrações individuais: `supabase/migrations/`
- Diagnóstico somente leitura: `supabase/validation/20261128_post_migration_diagnostics.sql`
- Interface de homologação: `index-v11.html`

## Sequência e execução

1. Faça backup do banco e dos arquivos do Storage.
2. Abra o SQL Editor do projeto Supabase correto e confirme que está em homologação.
3. Revise o pacote consolidado. Ele reúne, nesta ordem:
   - `20261127_purchase_groups.sql`
   - `20261128_multi_family_foundation.sql`
   - `20261128_family_invitations.sql`
   - `20261128_family_membership_hardening.sql`
   - `20261128_audit_trail.sql`
4. Execute `supabase/deploy/20261128_gestor_r4_v11.sql` como uma única transação.
5. Se houver qualquer erro, não tente executar trechos isolados às cegas. Registre a mensagem, verifique se a transação foi revertida e corrija o pacote antes de repetir.
6. Execute `supabase/validation/20261128_post_migration_diagnostics.sql` e revise cada resultado.
7. Faça os testes funcionais abaixo com contas independentes.

O pacote não concede automaticamente o papel de Platform Master. A concessão deve ser uma ação manual, feita por operador confiável no SQL Editor, somente após identificar e confirmar o UUID da conta autorizada:

```sql
insert into public.platform_admins(user_id)
values ('UUID-DA-CONTA-AUTORIZADA')
on conflict (user_id) do nothing;
```

Não execute o exemplo com o texto literal do placeholder. Não compartilhe a chave service_role nem credenciais administrativas.

## Testes obrigatórios

### A. Migração e integridade
- [ ] Tabelas `families`, `family_members`, `platform_admins`, `family_invitations` e `audit_events` existem.
- [ ] Coluna `purchase_lists.family_id` existe e não contém nulos.
- [ ] Usuários antigos com listas possuem vínculo familiar.
- [ ] Conferir manualmente qualquer lista cujo proprietário original não seja membro atual da família.
- [ ] RLS está habilitado nas tabelas sensíveis.
- [ ] Policies e triggers esperados aparecem no diagnóstico.
- [ ] A migração preservou as listas, produtos, ofertas, compras e pagamentos preexistentes.

### B. Isolamento entre famílias
Use pelo menos duas contas de teste, A e B, sem vínculos cruzados.
- [ ] Conta A só consulta dados da Família A.
- [ ] Conta B só consulta dados da Família B.
- [ ] Consultas diretas a IDs da outra família não retornam dados.
- [ ] Inserção, alteração ou exclusão usando IDs da outra família é negada.
- [ ] Usuário sem vínculo não consulta famílias, listas nem dados dependentes.

### C. Papéis e permissões
- [ ] Owner e admin consultam membros e auditoria.
- [ ] Editor cria e altera dados operacionais, mas não administra membros nem auditoria.
- [ ] Member e viewer não alteram dados operacionais.
- [ ] Admin não promove a si próprio ou a outro admin para owner/admin.
- [ ] Somente owner concede papel admin.
- [ ] Admin não altera nem remove owner/admin.
- [ ] Último owner não pode ser rebaixado nem removido.
- [ ] Nenhum membro altera `family_id` ou `user_id` de vínculo existente.
- [ ] O criador de nova família recebe owner automaticamente.

### D. Convites
- [ ] Owner cria convite para admin.
- [ ] Admin não consegue criar convite para admin.
- [ ] Admin consegue convidar editor, member e viewer.
- [ ] Link válido é aceito somente por conta autenticada com o e-mail convidado.
- [ ] Conta com e-mail diferente recebe recusa.
- [ ] Convite expirado é recusado.
- [ ] Convite já aceito não pode ser reutilizado.
- [ ] Cancelamento de convite pendente impede o aceite.
- [ ] Token em texto puro não é armazenado na tabela; somente o hash SHA-256.
- [ ] Aceite do convite cria o vínculo e permite alternar para a família convidante.
- [ ] Testar cadastro com confirmação por e-mail, garantindo que o parâmetro do convite seja preservado no redirecionamento.

### E. Auditoria
- [ ] Inclusão, alteração e exclusão de listas, produtos, ofertas, compras e pagamentos geram eventos.
- [ ] `actor_id`, `family_id`, entidade, ação e data estão corretos.
- [ ] Viewer e usuários de outras famílias não consultam auditoria.
- [ ] Exclusão em cascata não impede a exclusão do registro-pai.
- [ ] Confirmar a política de retenção e o tratamento de dados pessoais nos campos JSON de auditoria.

### F. Regressão da aplicação
- [ ] Login, cadastro, confirmação de e-mail e logout.
- [ ] Criar lista manualmente.
- [ ] Importar vários arquivos em uma compra consolidada.
- [ ] Adicionar, editar e remover produtos.
- [ ] Registrar e selecionar ofertas.
- [ ] Registrar compra parcial e compra completa.
- [ ] Registrar pagamentos e conferir painel financeiro.
- [ ] Exportar relatórios CSV e PDF.
- [ ] Alternar entre famílias e conferir recarga dos dados.
- [ ] Gerar, copiar, cancelar e aceitar convite.
- [ ] Confirmar que `index.html` de produção continua inalterado.

## Pontos técnicos a observar

- O aceite do convite usa uma RPC SECURITY DEFINER e confere o e-mail do JWT, o prazo e o uso único do convite.
- O token aleatório é criado no navegador, enviado ao banco somente como hash SHA-256 e aparece em texto puro apenas no link mostrado ao administrador no momento da criação.
- O convite é compartilhado manualmente. Envio automático de e-mail ainda não foi configurado.
- A migração de auditoria armazena snapshots JSON antigos/novos. Avalie retenção, minimização e eventual redação de dados pessoais antes de produção.
- O teste executado como postgres/service role não comprova RLS. Teste com sessões autenticadas reais de cada papel.
- Não publicar a V11 como versão principal enquanto qualquer teste de isolamento, autorização, convite, auditoria ou regressão falhar.

## Critério de liberação
A V11 só poderá substituir a versão principal após aprovação documentada de todos os testes acima, backup confirmado, diagnóstico sem inconsistências não explicadas e validação de segurança com duas ou mais famílias independentes.
