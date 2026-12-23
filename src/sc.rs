//! Modo "Suporte SC" (no estilo do UltraVNC Single Click).
//!
//! Ligado em tempo de compilação: se a variável de ambiente `SC_BROKER_URL`
//! existir no build, este executável vira o app compacto do cliente:
//! - só recebe conexões (tela pequena com ID e senha);
//! - já vem apontado para o servidor próprio (hbbs/hbbr);
//! - não instala nem deixa mexer nas configurações;
//! - aceita só a senha temporária (de uso único) e sem clique de aceite;
//! - mostra a lista de técnicos do broker (ver `sc_support_panel.dart`).
//!
//! Variáveis de build:
//!   SC_BROKER_URL          URL do broker, ex.: https://suporte.empresa.com.br:8443  (obrigatória)
//!   SC_CLIENT_KEY          client_key do broker.json
//!   SC_RENDEZVOUS_SERVER   endereço do hbbs, ex.: suporte.empresa.com.br
//!   SC_RS_PUB_KEY          conteúdo do id_ed25519.pub gerado pelo hbbs
//!   SC_RELAY_SERVER        endereço do hbbr (opcional; padrão = o mesmo host do hbbs)
//!   SC_APP_NAME            nome do app (opcional; padrão "SuporteSC"). Também separa a
//!                          configuração deste app da de um RustDesk que já esteja instalado.

use hbb_common::config::{self, BUILTIN_SETTINGS, HARD_SETTINGS, OVERWRITE_SETTINGS};

const BROKER_URL: Option<&str> = option_env!("SC_BROKER_URL");

#[inline]
pub fn is_enabled() -> bool {
    BROKER_URL.map_or(false, |s| !s.is_empty())
}

fn put(map: &mut std::collections::HashMap<String, String>, k: &str, v: Option<&str>) {
    if let Some(v) = v {
        if !v.is_empty() {
            map.insert(k.to_owned(), v.to_owned());
        }
    }
}

/// Aplica as configurações do modo SC. Chamado no início de `load_custom_client()`.
pub fn apply() {
    if !is_enabled() {
        return;
    }
    *config::APP_NAME.write().unwrap() = option_env!("SC_APP_NAME")
        .filter(|s| !s.is_empty())
        .unwrap_or("SuporteSC")
        .to_owned();

    {
        let mut hard = HARD_SETTINGS.write().unwrap();
        put(&mut hard, "conn-type", Some("incoming"));
        put(&mut hard, "disable-settings", Some("Y"));
        put(&mut hard, "disable-installation", Some("Y"));
        put(&mut hard, "disable-ab", Some("Y"));
        put(&mut hard, "disable-account", Some("Y"));
        // Lidas pela interface Flutter (bind.mainGetHardOption).
        put(&mut hard, "sc-broker-url", BROKER_URL);
        put(&mut hard, "sc-client-key", option_env!("SC_CLIENT_KEY"));
    }
    {
        // O RustDesk lê estas duas só de BUILTIN_SETTINGS.
        let mut builtin = BUILTIN_SETTINGS.write().unwrap();
        put(&mut builtin, "disable-change-id", Some("Y"));
        put(&mut builtin, "disable-change-permanent-password", Some("Y"));
    }
    {
        let mut over = OVERWRITE_SETTINGS.write().unwrap();
        put(&mut over, "custom-rendezvous-server", option_env!("SC_RENDEZVOUS_SERVER"));
        put(&mut over, "key", option_env!("SC_RS_PUB_KEY"));
        put(&mut over, "relay-server", option_env!("SC_RELAY_SERVER"));
        // Só senha temporária, que o RustDesk troca a cada login bem-sucedido.
        put(&mut over, "verification-method", Some("use-temporary-password"));
        // Quem tem a senha entra sem o cliente precisar clicar em "aceitar":
        // foi o próprio cliente que chamou o técnico.
        put(&mut over, "approve-mode", Some("password"));
        put(&mut over, "temporary-password-length", Some("8"));
        put(&mut over, "enable-lan-discovery", Some("N"));
        put(&mut over, "direct-server", Some("N"));
    }
}
