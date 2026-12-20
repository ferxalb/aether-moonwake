//! User-facing text of the floating bar in English, Spanish, Portuguese, French, German and Italian. English is the
//! source language and the fallback for every other locale. Pure data: no AppKit, so a missing translation fails a
//! test instead of showing an empty label.
const std = @import("std");

pub const Lang = enum(u8) { en, es, pt, fr, de, it };

pub const Str = enum {
    prompt,
    correction,
    field_label,
    ready,
    listening,
    starting,
    working,
    paused,
    paused_user,
    paused_takeover,
    paused_conflict,
    confirm_title,
    safety_title,
    confirm_sub,
    confirm_fallback,
    stopping,
    stopping_sub,
    done,
    done_sub,
    unverified,
    unverified_body,
    failed,
    failed_body,
    stopped,
    stopped_sub,
    allow,
    deny,
    new,
    edit,
    dismiss,
    dictate,
    stop_dictation,
    send,
    pause,
    resume_,
    stop,
    show_activity,
    hide_activity,
    activity,
    activity_empty,
    mic_unavailable,
    mic_off,
    mic_listening,
    notice_no_mic,
    notice_dictation_off,
    notice_submit,
    notice_runtime,
    menu_settings,
    menu_type,
    menu_speak,
    menu_stop,
    menu_hide,
    ann_done,
    ann_stopped,
    ann_paused,
    ann_unverified,
    ann_failed,
    request,
    ev_warning,
    ev_failure,
    ev_takeover,
    ev_done,
    ev_unverified,
    ev_stopped,
    act_click,
    act_double_click,
    act_type,
    act_key,
    act_scroll,
    act_drag,
    act_press,
    act_set_text,
    confirm_target,
    confirm_text,
    confirm_review,
};

const Row = [6][]const u8;
const Table = std.EnumArray(Str, Row);

//                 en, es, pt, fr, de, it
const table: Table = .init(.{
    .prompt = .{ "What should Moonwake do?", "¿Qué debe hacer Moonwake?", "O que o Moonwake deve fazer?", "Que doit faire Moonwake ?", "Was soll Moonwake tun?", "Cosa deve fare Moonwake?" },
    .correction = .{ "Add a correction…", "Añadir una corrección…", "Adicionar uma correção…", "Ajouter une correction…", "Korrektur hinzufügen …", "Aggiungi una correzione…" },
    .field_label = .{ "Moonwake instruction", "Instrucción para Moonwake", "Instrução para o Moonwake", "Instruction pour Moonwake", "Anweisung für Moonwake", "Istruzione per Moonwake" },
    .ready = .{ "Ready", "Listo", "Pronto", "Prêt", "Bereit", "Pronto" },
    .listening = .{ "Listening…", "Escuchando…", "Ouvindo…", "Écoute…", "Zuhören …", "In ascolto…" },
    .starting = .{ "Starting…", "Iniciando…", "Iniciando…", "Démarrage…", "Wird gestartet …", "Avvio…" },
    .working = .{ "Working…", "Trabajando…", "Trabalhando…", "En cours…", "Wird ausgeführt …", "In corso…" },
    .paused = .{ "Paused", "En pausa", "Em pausa", "En pause", "Pausiert", "In pausa" },
    .paused_user = .{ "Resume when you're ready", "Reanuda cuando quieras", "Retome quando quiser", "Reprenez quand vous voulez", "Setzen Sie fort, wenn Sie bereit sind", "Riprendi quando vuoi" },
    .paused_takeover = .{ "You took over", "Tomaste el control", "Você assumiu o controle", "Vous avez pris la main", "Sie haben übernommen", "Hai preso il controllo" },
    .paused_conflict = .{ "Conflicting input detected", "Se detectó una entrada en conflicto", "Entrada conflitante detectada", "Saisie en conflit détectée", "Widersprüchliche Eingabe erkannt", "Rilevato input in conflitto" },
    .confirm_title = .{ "Permission needed", "Permiso necesario", "Permissão necessária", "Autorisation requise", "Erlaubnis erforderlich", "Autorizzazione richiesta" },
    .safety_title = .{ "Safety check", "Comprobación de seguridad", "Verificação de segurança", "Contrôle de sécurité", "Sicherheitsprüfung", "Controllo di sicurezza" },
    .confirm_sub = .{ "Waiting for your decision", "Esperando tu decisión", "Aguardando sua decisão", "En attente de votre décision", "Wartet auf Ihre Entscheidung", "In attesa della tua decisione" },
    .confirm_fallback = .{ "Moonwake needs your confirmation.", "Moonwake necesita tu confirmación.", "O Moonwake precisa da sua confirmação.", "Moonwake a besoin de votre confirmation.", "Moonwake benötigt Ihre Bestätigung.", "Moonwake ha bisogno della tua conferma." },
    .stopping = .{ "Stopping…", "Deteniendo…", "Interrompendo…", "Arrêt…", "Wird gestoppt …", "Arresto…" },
    .stopping_sub = .{ "Cancelling the running task", "Cancelando la tarea en curso", "Cancelando a tarefa em andamento", "Annulation de la tâche en cours", "Laufende Aufgabe wird abgebrochen", "Annullamento dell'attività in corso" },
    .done = .{ "Done", "Hecho", "Concluído", "Terminé", "Fertig", "Fatto" },
    .done_sub = .{ "Completed and verified", "Completada y verificada", "Concluída e verificada", "Terminée et vérifiée", "Abgeschlossen und überprüft", "Completata e verificata" },
    .unverified = .{ "Result not verified", "Resultado sin verificar", "Resultado não verificado", "Résultat non vérifié", "Ergebnis nicht überprüft", "Risultato non verificato" },
    .unverified_body = .{ "Moonwake sent the action but saw no confirming change. Check the result yourself before repeating it.", "Moonwake envió la acción pero no vio ningún cambio que la confirme. Comprueba el resultado antes de repetirla.", "O Moonwake enviou a ação, mas não viu nenhuma mudança que a confirme. Verifique o resultado antes de repeti-la.", "Moonwake a envoyé l'action sans voir de changement qui la confirme. Vérifiez le résultat avant de la répéter.", "Moonwake hat die Aktion gesendet, aber keine bestätigende Änderung bemerkt. Prüfen Sie das Ergebnis, bevor Sie sie wiederholen.", "Moonwake ha inviato l'azione ma non ha visto alcuna modifica che la confermi. Controlla il risultato prima di ripeterla." },
    .failed = .{ "Couldn't finish the task", "No se pudo completar", "Não foi possível concluir", "Tâche non terminée", "Nicht abgeschlossen", "Attività non completata" },
    .failed_body = .{ "Edit the request and try again. Moonwake never repeats a task on its own.", "Edita la orden y vuelve a intentarlo. Moonwake nunca repite una tarea por su cuenta.", "Edite o pedido e tente de novo. O Moonwake nunca repete uma tarefa por conta própria.", "Modifiez la demande et réessayez. Moonwake ne répète jamais une tâche de lui-même.", "Bearbeiten Sie die Anfrage und versuchen Sie es erneut. Moonwake wiederholt nie von selbst eine Aufgabe.", "Modifica la richiesta e riprova. Moonwake non ripete mai un'attività da solo." },
    .stopped = .{ "Task stopped", "Tarea detenida", "Tarefa interrompida", "Tâche arrêtée", "Aufgabe gestoppt", "Attività arrestata" },
    .stopped_sub = .{ "Changes already made may remain.", "Los cambios ya realizados pueden permanecer.", "As alterações já feitas podem permanecer.", "Les modifications déjà effectuées peuvent subsister.", "Bereits vorgenommene Änderungen können bestehen bleiben.", "Le modifiche già effettuate potrebbero restare." },
    .allow = .{ "Allow", "Permitir", "Permitir", "Autoriser", "Erlauben", "Consenti" },
    .deny = .{ "Deny", "Rechazar", "Recusar", "Refuser", "Ablehnen", "Rifiuta" },
    .new = .{ "New", "Nueva", "Nova", "Nouvelle", "Neu", "Nuova" },
    .edit = .{ "Edit", "Editar", "Editar", "Modifier", "Bearbeiten", "Modifica" },
    .dismiss = .{ "Dismiss result", "Descartar resultado", "Dispensar resultado", "Fermer le résultat", "Ergebnis ausblenden", "Chiudi risultato" },
    .dictate = .{ "Dictate", "Dictar", "Ditar", "Dicter", "Diktieren", "Detta" },
    .stop_dictation = .{ "Stop dictation", "Detener dictado", "Parar ditado", "Arrêter la dictée", "Diktat beenden", "Interrompi dettatura" },
    .send = .{ "Send", "Enviar", "Enviar", "Envoyer", "Senden", "Invia" },
    .pause = .{ "Pause task", "Pausar tarea", "Pausar tarefa", "Mettre la tâche en pause", "Aufgabe pausieren", "Metti in pausa" },
    .resume_ = .{ "Resume task", "Reanudar tarea", "Retomar tarefa", "Reprendre la tâche", "Aufgabe fortsetzen", "Riprendi attività" },
    .stop = .{ "Stop task", "Detener tarea", "Interromper tarefa", "Arrêter la tâche", "Aufgabe stoppen", "Arresta attività" },
    .show_activity = .{ "Show activity", "Ver actividad", "Mostrar atividade", "Afficher l'activité", "Aktivität anzeigen", "Mostra attività" },
    .hide_activity = .{ "Hide activity", "Ocultar actividad", "Ocultar atividade", "Masquer l'activité", "Aktivität ausblenden", "Nascondi attività" },
    .activity = .{ "Activity", "Actividad", "Atividade", "Activité", "Aktivität", "Attività" },
    .activity_empty = .{ "No events yet", "Aún no hay eventos", "Ainda sem eventos", "Aucun événement pour l'instant", "Noch keine Ereignisse", "Nessun evento per ora" },
    .mic_unavailable = .{ "No microphone detected", "No se detectó micrófono", "Nenhum microfone detectado", "Aucun microphone détecté", "Kein Mikrofon erkannt", "Nessun microfono rilevato" },
    .mic_off = .{ "Off", "Desactivado", "Desativado", "Désactivé", "Aus", "Disattivato" },
    .mic_listening = .{ "Listening", "Escuchando", "Ouvindo", "À l'écoute", "Hört zu", "In ascolto" },
    .notice_no_mic = .{ "No microphone detected. Type your request instead.", "No se detectó micrófono. Escribe tu orden.", "Nenhum microfone detectado. Digite seu pedido.", "Aucun microphone détecté. Saisissez votre demande.", "Kein Mikrofon erkannt. Geben Sie Ihre Anfrage ein.", "Nessun microfono rilevato. Scrivi la tua richiesta." },
    .notice_dictation_off = .{ "Dictation is off. Allow it in Settings > Voice, or type your request.", "El dictado está desactivado. Actívalo en Ajustes > Voz o escribe tu orden.", "O ditado está desativado. Ative em Ajustes > Voz ou digite seu pedido.", "La dictée est désactivée. Activez-la dans Réglages > Voix ou saisissez votre demande.", "Diktat ist aus. Erlauben Sie es unter Einstellungen > Sprache oder tippen Sie.", "La dettatura è disattivata. Attivala in Impostazioni > Voce o scrivi la richiesta." },
    .notice_submit = .{ "Unable to submit the request right now.", "No se puede enviar la orden ahora.", "Não foi possível enviar o pedido agora.", "Impossible d'envoyer la demande pour l'instant.", "Die Anfrage kann gerade nicht gesendet werden.", "Impossibile inviare la richiesta ora." },
    .notice_runtime = .{ "Moonwake can't start right now.", "Moonwake no puede iniciarse ahora.", "O Moonwake não pôde iniciar agora.", "Moonwake ne peut pas démarrer pour l'instant.", "Moonwake kann gerade nicht starten.", "Moonwake non può avviarsi ora." },
    .menu_settings = .{ "Settings…", "Ajustes…", "Ajustes…", "Réglages…", "Einstellungen …", "Impostazioni…" },
    .menu_type = .{ "Type Instead", "Escribir en su lugar", "Digitar em vez disso", "Saisir au clavier", "Stattdessen tippen", "Scrivi invece" },
    .menu_speak = .{ "Speak Instead", "Hablar en su lugar", "Falar em vez disso", "Dicter à la place", "Stattdessen sprechen", "Parla invece" },
    .menu_stop = .{ "Stop Task", "Detener tarea", "Interromper tarefa", "Arrêter la tâche", "Aufgabe stoppen", "Arresta attività" },
    .menu_hide = .{ "Hide Moonwake", "Ocultar Moonwake", "Ocultar o Moonwake", "Masquer Moonwake", "Moonwake ausblenden", "Nascondi Moonwake" },
    .ann_done = .{ "Done.", "Hecho.", "Concluído.", "Terminé.", "Fertig.", "Fatto." },
    .ann_stopped = .{ "Stopped.", "Detenida.", "Interrompida.", "Arrêtée.", "Gestoppt.", "Arrestata." },
    .ann_paused = .{ "Paused.", "En pausa.", "Em pausa.", "En pause.", "Pausiert.", "In pausa." },
    .ann_unverified = .{ "Unverified: action sent, no visible change confirmed.", "Sin verificar: acción enviada, sin cambio visible confirmado.", "Não verificado: ação enviada, nenhuma mudança visível confirmada.", "Non vérifié : action envoyée, aucun changement visible confirmé.", "Nicht überprüft: Aktion gesendet, keine sichtbare Änderung bestätigt.", "Non verificato: azione inviata, nessuna modifica visibile confermata." },
    .ann_failed = .{ "Moonwake could not finish the task.", "Moonwake no pudo completar la tarea.", "O Moonwake não conseguiu concluir a tarefa.", "Moonwake n'a pas pu terminer la tâche.", "Moonwake konnte die Aufgabe nicht abschließen.", "Moonwake non è riuscito a completare l'attività." },
    .request = .{ "Request", "Petición", "Pedido", "Demande", "Anfrage", "Richiesta" },
    .ev_warning = .{ "Warning", "Advertencia", "Aviso", "Avertissement", "Warnung", "Avviso" },
    .ev_failure = .{ "Failed", "Falló", "Falhou", "Échec", "Fehlgeschlagen", "Non riuscito" },
    .ev_takeover = .{ "You took over", "Tomaste el control", "Você assumiu o controle", "Vous avez pris la main", "Sie haben übernommen", "Hai preso il controllo" },
    .ev_done = .{ "Done", "Hecho", "Concluído", "Terminé", "Fertig", "Fatto" },
    .ev_unverified = .{ "Not verified", "Sin verificar", "Não verificado", "Non vérifié", "Nicht überprüft", "Non verificato" },
    .ev_stopped = .{ "Stopped", "Detenida", "Interrompida", "Arrêtée", "Gestoppt", "Arrestata" },
    .act_click = .{ "Click", "Hacer clic", "Clicar", "Cliquer", "Klicken", "Fai clic" },
    .act_double_click = .{ "Double-Click", "Doble clic", "Clique duplo", "Double-cliquer", "Doppelklicken", "Doppio clic" },
    .act_type = .{ "Type Text", "Escribir texto", "Digitar texto", "Saisir du texte", "Text eingeben", "Scrivi testo" },
    .act_key = .{ "Press Key", "Pulsar tecla", "Pressionar tecla", "Appuyer sur une touche", "Taste drücken", "Premi tasto" },
    .act_scroll = .{ "Scroll", "Desplazar", "Rolar", "Faire défiler", "Scrollen", "Scorri" },
    .act_drag = .{ "Drag", "Arrastrar", "Arrastar", "Faire glisser", "Ziehen", "Trascina" },
    .act_press = .{ "Press Control", "Pulsar control", "Pressionar controle", "Activer le contrôle", "Steuerelement drücken", "Premi controllo" },
    .act_set_text = .{ "Set Text", "Establecer texto", "Definir texto", "Définir le texte", "Text festlegen", "Imposta testo" },
    .confirm_target = .{ "Target", "Objetivo", "Alvo", "Cible", "Ziel", "Bersaglio" },
    .confirm_text = .{ "Text", "Texto", "Texto", "Texte", "Text", "Testo" },
    .confirm_review = .{ "Review before you allow it.", "Revísalo antes de permitirlo.", "Revise antes de permitir.", "Vérifiez avant d'autoriser.", "Prüfen Sie vor dem Erlauben.", "Controlla prima di consentire." },
});

pub fn tr(lang: Lang, s: Str) []const u8 {
    return table.get(s)[@backingInt(lang)];
}

/// The supported language for a BCP 47 tag such as `es-MX` or `pt_BR`; English for anything else.
pub fn langFromTag(tag: []const u8) Lang {
    for (std.enums.values(Lang)) |l| {
        if (tag.len >= 2 and std.ascii.eqlIgnoreCase(tag[0..2], @tagName(l)) and (tag.len == 2 or tag[2] == '-' or tag[2] == '_')) return l;
    }
    return .en;
}

test "every string exists in all six languages" {
    for (std.enums.values(Str)) |s| {
        for (std.enums.values(Lang)) |l| {
            const t = tr(l, s);
            try std.testing.expect(t.len > 0);
            try std.testing.expect(std.unicode.utf8ValidateSlice(t));
        }
    }
}

test "translations differ from English where the languages differ" {
    try std.testing.expect(!std.mem.eql(u8, tr(.en, .allow), tr(.de, .allow)));
    try std.testing.expectEqualStrings("Deny", tr(.en, .deny));
    try std.testing.expectEqualStrings("Rechazar", tr(.es, .deny));
}

test "language tags resolve and fall back to English" {
    try std.testing.expectEqual(Lang.es, langFromTag("es-MX"));
    try std.testing.expectEqual(Lang.pt, langFromTag("pt_BR"));
    try std.testing.expectEqual(Lang.de, langFromTag("de"));
    try std.testing.expectEqual(Lang.en, langFromTag("en-GB"));
    try std.testing.expectEqual(Lang.en, langFromTag("ja-JP"));
    try std.testing.expectEqual(Lang.en, langFromTag("fra"));
    try std.testing.expectEqual(Lang.en, langFromTag(""));
}

test "words spoken before a timeline entry stay short enough for the fixed buffer" {
    for ([_]Str{ .ev_warning, .ev_failure, .ev_takeover, .ev_done, .ev_unverified, .ev_stopped }) |s| {
        for (std.enums.values(Lang)) |l| try std.testing.expect(tr(l, s).len <= 32);
    }
}
