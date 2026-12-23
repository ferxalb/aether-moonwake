//! Text of the welcome window, the Settings window and the menu in English, Spanish, Portuguese, French, German and
//! Italian. English is the source language. Pure data, tested for completeness, so a missing translation fails a test.
//! `%s` marks the one place a string takes a runtime value (the shortcut label, a permission name).
const std = @import("std");
const strings = @import("mac_hud_strings.zig");

pub const Lang = strings.Lang;

pub const Str = enum {
    // welcome
    welcome_title,
    welcome_sub,
    w_bar_t,
    w_bar_d,
    w_local_t,
    w_local_d,
    w_decide_t,
    w_decide_d,
    try_local,
    configure_ai,
    // first task and permissions
    setup_title,
    setup_sub,
    demo_title,
    demo_body,
    demo_run,
    demo_need,
    done_btn,
    // settings panes
    pane_general,
    pane_permissions,
    pane_intelligence,
    pane_voice,
    settings_title,
    // general
    launch_login,
    login_hint,
    login_approval,
    login_failed,
    login_unavailable,
    shortcut,
    shortcut_hint,
    shortcut_busy,
    language,
    lang_system,
    input_hint,
    approvals,
    approvals_auto,
    approvals_ask,
    approvals_auto_hint,
    approvals_ask_hint,
    // permissions
    perm_ax,
    perm_ax_why,
    perm_sc,
    perm_sc_why,
    perm_mic,
    perm_mic_why,
    perm_granted,
    perm_denied,
    perm_unknown,
    perm_grant,
    perm_open,
    perm_restart,
    // intelligence
    execution,
    mode,
    mode_local,
    mode_ai,
    mode_local_hint,
    mode_ai_hint,
    provider,
    openai,
    not_configured,
    configured,
    configure,
    keychain_hint,
    model,
    effort,
    api_key,
    paste_save,
    remove_key,
    key_saved,
    key_removed,
    key_invalid,
    key_failed,
    // voice
    dictation,
    dictation_hint,
    dictation_local,
    mic_device,
    mic_default,
    typed_forced,
    // menu
    menu_status_local,
    menu_status_ai,
    menu_status_busy,
    menu_open,
    menu_dictate,
    menu_stop_dictate,
    menu_pause,
    menu_resume,
    menu_stop,
    menu_settings,
    menu_about,
    menu_quit,
    menu_welcome,
};

const Row = [6][]const u8;

//                 en, es, pt, fr, de, it
const table: std.EnumArray(Str, Row) = .init(.{
    .welcome_title = .{ "Welcome to Moonwake", "Te damos la bienvenida a Moonwake", "Boas-vindas ao Moonwake", "Bienvenue dans Moonwake", "Willkommen bei Moonwake", "Benvenuto in Moonwake" },
    .welcome_sub = .{ "Control your apps without leaving what you're doing.", "Controla tus apps sin dejar lo que estás haciendo.", "Controle seus apps sem sair do que você está fazendo.", "Pilotez vos apps sans quitter ce que vous faites.", "Steuern Sie Apps, ohne Ihre Arbeit zu unterbrechen.", "Controlla le tue app senza lasciare ciò che stai facendo." },
    .w_bar_t = .{ "Open the bar", "Abre la barra", "Abra a barra", "Ouvrez la barre", "Leiste öffnen", "Apri la barra" },
    .w_bar_d = .{ "Press %s from any app.", "Pulsa %s desde cualquier app.", "Pressione %s em qualquer app.", "Appuyez sur %s depuis n'importe quelle app.", "Drücken Sie %s in jeder App.", "Premi %s da qualsiasi app." },
    .w_local_t = .{ "Start locally", "Empieza en local", "Comece localmente", "Commencez en local", "Lokal starten", "Inizia in locale" },
    .w_local_d = .{ "Try commands without connecting an account.", "Prueba comandos sin conectar una cuenta.", "Teste comandos sem conectar uma conta.", "Essayez des commandes sans connecter de compte.", "Probieren Sie Befehle ohne Konto aus.", "Prova i comandi senza collegare un account." },
    .w_decide_t = .{ "You decide", "Tú decides", "Você decide", "Vous décidez", "Sie entscheiden", "Decidi tu" },
    .w_decide_d = .{ "Review actions that need permission.", "Revisa las acciones que requieren permiso.", "Revise as ações que exigem permissão.", "Vérifiez les actions qui demandent votre accord.", "Prüfen Sie Aktionen, die Ihre Erlaubnis brauchen.", "Controlla le azioni che richiedono il tuo permesso." },
    .try_local = .{ "Try locally", "Probar en local", "Testar localmente", "Essayer en local", "Lokal testen", "Prova in locale" },
    .configure_ai = .{ "Configure AI", "Configurar IA", "Configurar IA", "Configurer l'IA", "KI einrichten", "Configura l'IA" },
    .setup_title = .{ "Allow Moonwake to see and act", "Permite que Moonwake vea y actúe", "Permita que o Moonwake veja e aja", "Autorisez Moonwake à voir et agir", "Moonwake Zugriff erlauben", "Consenti a Moonwake di vedere e agire" },
    .setup_sub = .{ "Grant each permission only when you need it. Nothing leaves your Mac in local mode.", "Concede cada permiso solo cuando lo necesites. En modo local no sale nada de tu Mac.", "Conceda cada permissão apenas quando precisar. No modo local, nada sai do seu Mac.", "N'accordez chaque autorisation qu'au besoin. En mode local, rien ne quitte votre Mac.", "Erteilen Sie jede Berechtigung erst bei Bedarf. Im lokalen Modus verlässt nichts Ihren Mac.", "Concedi ogni permesso solo quando serve. In modalità locale nulla lascia il tuo Mac." },
    .demo_title = .{ "Try a first task", "Prueba una primera tarea", "Experimente uma primeira tarefa", "Essayez une première tâche", "Erste Aufgabe ausprobieren", "Prova un primo compito" },
    .demo_body = .{ "Opens the bar and lists the commands Moonwake runs locally. It changes nothing on your Mac.", "Abre la barra y muestra los comandos que Moonwake ejecuta en local. No cambia nada en tu Mac.", "Abre a barra e lista os comandos que o Moonwake executa localmente. Não altera nada no seu Mac.", "Ouvre la barre et liste les commandes exécutées en local. Rien ne change sur votre Mac.", "Öffnet die Leiste und zeigt die lokalen Befehle. Auf Ihrem Mac wird nichts verändert.", "Apre la barra ed elenca i comandi eseguiti in locale. Non cambia nulla sul tuo Mac." },
    .demo_run = .{ "Show local commands", "Ver comandos locales", "Ver comandos locais", "Voir les commandes locales", "Lokale Befehle anzeigen", "Mostra comandi locali" },
    .demo_need = .{ "Grant Accessibility first to run tasks that control apps.", "Concede Accesibilidad primero para tareas que controlen apps.", "Conceda Acessibilidade antes para tarefas que controlam apps.", "Accordez d'abord Accessibilité pour piloter des apps.", "Erteilen Sie zuerst Bedienungshilfen, um Apps zu steuern.", "Concedi prima Accessibilità per controllare le app." },
    .done_btn = .{ "Done", "Listo", "Concluir", "Terminer", "Fertig", "Fine" },
    .pane_general = .{ "General", "General", "Geral", "Général", "Allgemein", "Generale" },
    .pane_permissions = .{ "Permissions", "Permisos", "Permissões", "Autorisations", "Berechtigungen", "Permessi" },
    .pane_intelligence = .{ "Intelligence", "Inteligencia", "Inteligência", "Intelligence", "Intelligenz", "Intelligenza" },
    .pane_voice = .{ "Voice", "Voz", "Voz", "Voix", "Sprache", "Voce" },
    .settings_title = .{ "Moonwake Settings", "Ajustes de Moonwake", "Ajustes do Moonwake", "Réglages de Moonwake", "Moonwake-Einstellungen", "Impostazioni di Moonwake" },
    .launch_login = .{ "Open at login", "Abrir al iniciar sesión", "Abrir ao iniciar sessão", "Ouvrir à l'ouverture de session", "Bei der Anmeldung öffnen", "Apri all'accesso" },
    .login_hint = .{ "Moonwake starts quietly in the menu bar.", "Moonwake se inicia en silencio en la barra de menús.", "O Moonwake inicia discretamente na barra de menus.", "Moonwake démarre discrètement dans la barre des menus.", "Moonwake startet unauffällig in der Menüleiste.", "Moonwake si avvia in silenzio nella barra dei menu." },
    .login_approval = .{ "Approve Moonwake in System Settings > General > Login Items.", "Aprueba Moonwake en Ajustes del Sistema > General > Ítems de inicio.", "Aprove o Moonwake em Ajustes do Sistema > Geral > Itens de login.", "Approuvez Moonwake dans Réglages Système > Général > Ouverture.", "Genehmigen Sie Moonwake unter Systemeinstellungen > Allgemein > Anmeldeobjekte.", "Approva Moonwake in Impostazioni di Sistema > Generali > Elementi login." },
    .login_failed = .{ "macOS could not change this. Install Moonwake in Applications and try again.", "macOS no pudo cambiarlo. Instala Moonwake en Aplicaciones e inténtalo de nuevo.", "O macOS não conseguiu alterar. Instale o Moonwake em Aplicativos e tente de novo.", "macOS n'a pas pu le modifier. Installez Moonwake dans Applications et réessayez.", "macOS konnte das nicht ändern. Installieren Sie Moonwake in Programme und versuchen Sie es erneut.", "macOS non ha potuto modificarlo. Installa Moonwake in Applicazioni e riprova." },
    .login_unavailable = .{ "Opening at login works once Moonwake is installed in the Applications folder.", "Abrir al iniciar sesión funciona cuando Moonwake está instalado en la carpeta Aplicaciones.", "Abrir ao iniciar sessão funciona quando o Moonwake está instalado na pasta Aplicativos.", "L'ouverture à la connexion fonctionne une fois Moonwake installé dans le dossier Applications.", "Das Öffnen bei der Anmeldung funktioniert, sobald Moonwake im Ordner Programme installiert ist.", "L'apertura all'accesso funziona dopo aver installato Moonwake nella cartella Applicazioni." },
    .shortcut = .{ "Open the bar", "Abrir la barra", "Abrir a barra", "Ouvrir la barre", "Leiste öffnen", "Apri la barra" },
    .shortcut_hint = .{ "A global shortcut that works in any app.", "Un atajo global que funciona en cualquier app.", "Um atalho global que funciona em qualquer app.", "Un raccourci global qui fonctionne dans toute app.", "Ein globales Kürzel, das in jeder App funktioniert.", "Una scorciatoia globale che funziona in ogni app." },
    .shortcut_busy = .{ "%s is already used by another app. Your previous shortcut is kept.", "%s ya lo usa otra app. Se mantiene tu atajo anterior.", "%s já é usado por outro app. O atalho anterior foi mantido.", "%s est déjà utilisé par une autre app. Votre raccourci précédent est conservé.", "%s wird bereits von einer anderen App verwendet. Das bisherige Kürzel bleibt aktiv.", "%s è già usata da un'altra app. Resta la scorciatoia precedente." },
    .language = .{ "Language", "Idioma", "Idioma", "Langue", "Sprache", "Lingua" },
    .lang_system = .{ "System", "Sistema", "Sistema", "Système", "System", "Sistema" },
    .input_hint = .{ "You type by default. The microphone stays off until you start dictation.", "Escribes por defecto. El micrófono sigue apagado hasta que inicies el dictado.", "Você digita por padrão. O microfone fica desligado até você iniciar o ditado.", "La saisie au clavier est le mode par défaut. Le micro reste coupé jusqu'à la dictée.", "Standard ist Tippen. Das Mikrofon bleibt aus, bis Sie das Diktat starten.", "Si scrive per impostazione predefinita. Il microfono resta spento finché non avvii la dettatura." },
    .approvals = .{ "Approvals", "Aprobaciones", "Aprovações", "Approbations", "Freigaben", "Approvazioni" },
    .approvals_auto = .{ "Auto", "Auto", "Auto", "Auto", "Auto", "Auto" },
    .approvals_ask = .{ "Ask", "Preguntar", "Perguntar", "Demander", "Fragen", "Chiedi" },
    .approvals_auto_hint = .{ "Asks only before severe actions: payments, irreversible deletion, passwords, or sending and deleting you did not ask for.", "Solo pregunta antes de acciones graves: pagos, borrado irreversible, contraseñas, o envíos y borrados que no pediste.", "Pergunta só antes de ações graves: pagamentos, exclusão irreversível, senhas, ou envios e exclusões que você não pediu.", "Ne demande que pour les actions graves : paiements, suppression irréversible, mots de passe, ou envois et suppressions non demandés.", "Fragt nur vor schwerwiegenden Aktionen: Zahlungen, endgültiges Löschen, Passwörter oder nicht verlangtes Senden und Löschen.", "Chiede solo prima di azioni gravi: pagamenti, eliminazioni irreversibili, password, o invii ed eliminazioni non richiesti." },
    .approvals_ask_hint = .{ "Asks before every consequential step and before taking foreground control.", "Pregunta antes de cada paso con consecuencias y antes de tomar el control en primer plano.", "Pergunta antes de cada passo com consequências e antes de assumir o controle em primeiro plano.", "Demande avant chaque étape sensible et avant de prendre le contrôle au premier plan.", "Fragt vor jedem folgenreichen Schritt und vor der Übernahme im Vordergrund.", "Chiede prima di ogni passo rilevante e prima di prendere il controllo in primo piano." },
    .perm_ax = .{ "Accessibility", "Accesibilidad", "Acessibilidade", "Accessibilité", "Bedienungshilfen", "Accessibilità" },
    .perm_ax_why = .{ "Lets Moonwake find and press controls in other apps.", "Permite a Moonwake encontrar y pulsar controles en otras apps.", "Permite ao Moonwake encontrar e acionar controles em outros apps.", "Permet à Moonwake de trouver et d'activer des contrôles dans d'autres apps.", "Erlaubt Moonwake, Bedienelemente in anderen Apps zu finden und zu betätigen.", "Permette a Moonwake di trovare e premere i controlli in altre app." },
    .perm_sc = .{ "Screen Recording", "Grabación de pantalla", "Gravação de tela", "Enregistrement de l'écran", "Bildschirmaufnahme", "Registrazione schermo" },
    .perm_sc_why = .{ "Lets Moonwake verify results on screen. Pixels stay on your Mac in local mode.", "Permite a Moonwake verificar resultados en pantalla. En modo local los píxeles no salen de tu Mac.", "Permite ao Moonwake verificar resultados na tela. No modo local, os pixels ficam no seu Mac.", "Permet à Moonwake de vérifier les résultats à l'écran. En mode local, les pixels restent sur votre Mac.", "Erlaubt Moonwake, Ergebnisse auf dem Bildschirm zu prüfen. Im lokalen Modus bleiben Pixel auf Ihrem Mac.", "Permette a Moonwake di verificare i risultati sullo schermo. In locale i pixel restano sul tuo Mac." },
    .perm_mic = .{ "Microphone", "Micrófono", "Microfone", "Microphone", "Mikrofon", "Microfono" },
    .perm_mic_why = .{ "Only needed for dictation, and only while you dictate.", "Solo hace falta para dictar, y solo mientras dictas.", "Necessário apenas para ditar, e só enquanto você dita.", "Nécessaire uniquement pour la dictée, et seulement pendant celle-ci.", "Nur für Diktat nötig, und nur während Sie diktieren.", "Serve solo per la dettatura, e solo mentre detti." },
    .perm_granted = .{ "Granted", "Concedido", "Concedida", "Accordée", "Erteilt", "Concesso" },
    .perm_denied = .{ "Not granted", "No concedido", "Não concedida", "Non accordée", "Nicht erteilt", "Non concesso" },
    .perm_unknown = .{ "Not requested", "No solicitado", "Não solicitada", "Non demandée", "Nicht angefragt", "Non richiesto" },
    .perm_grant = .{ "Grant…", "Conceder…", "Conceder…", "Accorder…", "Erteilen …", "Concedi…" },
    .perm_open = .{ "Open System Settings", "Abrir Ajustes del Sistema", "Abrir Ajustes do Sistema", "Ouvrir Réglages Système", "Systemeinstellungen öffnen", "Apri Impostazioni di Sistema" },
    .perm_restart = .{ "macOS applies a new Screen Recording grant after Moonwake restarts.", "macOS aplica un nuevo permiso de grabación de pantalla al reiniciar Moonwake.", "O macOS aplica uma nova permissão de gravação de tela após reiniciar o Moonwake.", "macOS applique une nouvelle autorisation d'enregistrement après le redémarrage de Moonwake.", "macOS wendet eine neue Bildschirmaufnahme-Berechtigung nach einem Neustart von Moonwake an.", "macOS applica un nuovo permesso di registrazione dopo il riavvio di Moonwake." },
    .execution = .{ "Execution", "Ejecución", "Execução", "Exécution", "Ausführung", "Esecuzione" },
    .mode = .{ "Mode", "Modo", "Modo", "Mode", "Modus", "Modalità" },
    .mode_local = .{ "Local", "Local", "Local", "Local", "Lokal", "Locale" },
    .mode_ai = .{ "AI-assisted", "Con IA", "Com IA", "Avec IA", "KI-gestützt", "Con IA" },
    .mode_local_hint = .{ "In local mode, instructions stay on your Mac.", "En modo local, las instrucciones se quedan en tu Mac.", "No modo local, as instruções ficam no seu Mac.", "En mode local, les instructions restent sur votre Mac.", "Im lokalen Modus bleiben Anweisungen auf Ihrem Mac.", "In modalità locale le istruzioni restano sul tuo Mac." },
    .mode_ai_hint = .{ "Requests Moonwake cannot run locally may send your text, a desktop map and screenshots to OpenAI.", "Las peticiones que Moonwake no puede ejecutar en local pueden enviar tu texto, un mapa del escritorio y capturas a OpenAI.", "Pedidos que o Moonwake não executa localmente podem enviar seu texto, um mapa da área de trabalho e capturas à OpenAI.", "Les demandes non exécutables en local peuvent envoyer votre texte, une carte du bureau et des captures à OpenAI.", "Anfragen, die lokal nicht ausführbar sind, können Text, Desktop-Übersicht und Screenshots an OpenAI senden.", "Le richieste non eseguibili in locale possono inviare testo, mappa del desktop e schermate a OpenAI." },
    .provider = .{ "Provider", "Proveedor", "Provedor", "Fournisseur", "Anbieter", "Provider" },
    .openai = .{ "OpenAI", "OpenAI", "OpenAI", "OpenAI", "OpenAI", "OpenAI" },
    .not_configured = .{ "Not configured", "Sin configurar", "Não configurado", "Non configuré", "Nicht eingerichtet", "Non configurato" },
    .configured = .{ "Key saved in Keychain", "Clave guardada en el llavero", "Chave salva no Chaveiro", "Clé enregistrée dans le trousseau", "Schlüssel im Schlüsselbund gespeichert", "Chiave salvata nel portachiavi" },
    .configure = .{ "Configure…", "Configurar…", "Configurar…", "Configurer…", "Einrichten …", "Configura…" },
    .keychain_hint = .{ "Keys are stored in the macOS Keychain.", "Las claves se guardan en el llavero de macOS.", "As chaves ficam no Chaveiro do macOS.", "Les clés sont conservées dans le trousseau macOS.", "Schlüssel liegen im macOS-Schlüsselbund.", "Le chiavi sono nel portachiavi di macOS." },
    .model = .{ "Model", "Modelo", "Modelo", "Modèle", "Modell", "Modello" },
    .effort = .{ "Reasoning effort", "Esfuerzo de razonamiento", "Esforço de raciocínio", "Effort de raisonnement", "Denkaufwand", "Impegno di ragionamento" },
    .api_key = .{ "API key", "Clave de API", "Chave de API", "Clé d'API", "API-Schlüssel", "Chiave API" },
    .paste_save = .{ "Paste & Save", "Pegar y guardar", "Colar e salvar", "Coller et enregistrer", "Einfügen und sichern", "Incolla e salva" },
    .remove_key = .{ "Remove key", "Quitar clave", "Remover chave", "Supprimer la clé", "Schlüssel entfernen", "Rimuovi chiave" },
    .key_saved = .{ "Key saved to the Keychain.", "Clave guardada en el llavero.", "Chave salva no Chaveiro.", "Clé enregistrée dans le trousseau.", "Schlüssel im Schlüsselbund gesichert.", "Chiave salvata nel portachiavi." },
    .key_removed = .{ "Key removed.", "Clave eliminada.", "Chave removida.", "Clé supprimée.", "Schlüssel entfernt.", "Chiave rimossa." },
    .key_invalid = .{ "The clipboard does not hold a valid OpenAI key.", "El portapapeles no contiene una clave de OpenAI válida.", "A área de transferência não contém uma chave OpenAI válida.", "Le presse-papiers ne contient pas de clé OpenAI valide.", "Die Zwischenablage enthält keinen gültigen OpenAI-Schlüssel.", "Gli appunti non contengono una chiave OpenAI valida." },
    .key_failed = .{ "The Keychain could not be updated.", "No se pudo actualizar el llavero.", "Não foi possível atualizar o Chaveiro.", "Le trousseau n'a pas pu être mis à jour.", "Der Schlüsselbund konnte nicht aktualisiert werden.", "Impossibile aggiornare il portachiavi." },
    .dictation = .{ "Allow dictation", "Permitir dictado", "Permitir ditado", "Autoriser la dictée", "Diktat erlauben", "Consenti dettatura" },
    .dictation_hint = .{ "Dictation starts only when you press the microphone button or choose Start Dictation. Speech is sent to OpenAI for transcription.", "El dictado solo empieza cuando pulsas el botón del micrófono o eliges Iniciar dictado. El audio se envía a OpenAI para transcribirlo.", "O ditado só começa quando você pressiona o botão do microfone ou escolhe Iniciar ditado. A fala é enviada à OpenAI para transcrição.", "La dictée ne démarre que si vous appuyez sur le bouton du micro ou choisissez Démarrer la dictée. La voix est envoyée à OpenAI pour transcription.", "Diktat startet nur, wenn Sie die Mikrofontaste drücken oder Diktat starten wählen. Sprache wird zur Transkription an OpenAI gesendet.", "La dettatura parte solo quando premi il pulsante del microfono o scegli Avvia dettatura. Il parlato viene inviato a OpenAI per la trascrizione." },
    .dictation_local = .{ "Dictation needs AI-assisted mode and an OpenAI key.", "El dictado necesita el modo con IA y una clave de OpenAI.", "O ditado exige o modo com IA e uma chave OpenAI.", "La dictée nécessite le mode avec IA et une clé OpenAI.", "Diktat braucht den KI-Modus und einen OpenAI-Schlüssel.", "La dettatura richiede la modalità con IA e una chiave OpenAI." },
    .mic_device = .{ "Input device", "Dispositivo de entrada", "Dispositivo de entrada", "Périphérique d'entrée", "Eingabegerät", "Dispositivo di ingresso" },
    .mic_default = .{ "System default", "Predeterminado del sistema", "Padrão do sistema", "Par défaut du système", "Systemstandard", "Predefinito di sistema" },
    .typed_forced = .{ "MOONWAKE_INPUT=typed is set: the microphone is disabled for this run.", "MOONWAKE_INPUT=typed está activo: el micrófono está desactivado en esta ejecución.", "MOONWAKE_INPUT=typed está ativo: o microfone está desativado nesta execução.", "MOONWAKE_INPUT=typed est défini : le micro est désactivé pour cette session.", "MOONWAKE_INPUT=typed ist gesetzt: Das Mikrofon ist für diesen Lauf deaktiviert.", "MOONWAKE_INPUT=typed è impostato: il microfono è disattivato per questa esecuzione." },
    .menu_status_local = .{ "Moonwake · Local", "Moonwake · Local", "Moonwake · Local", "Moonwake · Local", "Moonwake · Lokal", "Moonwake · Locale" },
    .menu_status_ai = .{ "Moonwake · AI-assisted", "Moonwake · Con IA", "Moonwake · Com IA", "Moonwake · Avec IA", "Moonwake · KI-gestützt", "Moonwake · Con IA" },
    .menu_status_busy = .{ "Working on a task", "Trabajando en una tarea", "Executando uma tarefa", "Tâche en cours", "Aufgabe läuft", "Attività in corso" },
    .menu_open = .{ "Open Moonwake", "Abrir Moonwake", "Abrir o Moonwake", "Ouvrir Moonwake", "Moonwake öffnen", "Apri Moonwake" },
    .menu_dictate = .{ "Start Dictation", "Iniciar dictado", "Iniciar ditado", "Démarrer la dictée", "Diktat starten", "Avvia dettatura" },
    .menu_stop_dictate = .{ "Stop Dictation", "Detener dictado", "Parar ditado", "Arrêter la dictée", "Diktat beenden", "Interrompi dettatura" },
    .menu_pause = .{ "Pause Task", "Pausar tarea", "Pausar tarefa", "Mettre la tâche en pause", "Aufgabe pausieren", "Metti in pausa" },
    .menu_resume = .{ "Resume Task", "Reanudar tarea", "Retomar tarefa", "Reprendre la tâche", "Aufgabe fortsetzen", "Riprendi attività" },
    .menu_stop = .{ "Stop Task", "Detener tarea", "Interromper tarefa", "Arrêter la tâche", "Aufgabe stoppen", "Arresta attività" },
    .menu_settings = .{ "Settings…", "Ajustes…", "Ajustes…", "Réglages…", "Einstellungen …", "Impostazioni…" },
    .menu_about = .{ "About Moonwake", "Acerca de Moonwake", "Sobre o Moonwake", "À propos de Moonwake", "Über Moonwake", "Informazioni su Moonwake" },
    .menu_quit = .{ "Quit Moonwake", "Salir de Moonwake", "Sair do Moonwake", "Quitter Moonwake", "Moonwake beenden", "Esci da Moonwake" },
    .menu_welcome = .{ "Welcome…", "Bienvenida…", "Boas-vindas…", "Bienvenue…", "Willkommen …", "Benvenuto…" },
});

pub fn tr(lang: Lang, s: Str) []const u8 {
    return table.get(s)[@backingInt(lang)];
}

/// `tr` with the first `%s` replaced by `value`, written NUL-terminated into `out`. Truncates rather than overflowing.
pub fn fmt(lang: Lang, s: Str, value: []const u8, out: []u8) [:0]const u8 {
    if (out.len == 0) return out[0..0 :0];
    const t = tr(lang, s);
    const at = std.mem.indexOf(u8, t, "%s") orelse t.len;
    var n: usize = 0;
    const room = out.len - 1;
    for ([_][]const u8{ t[0..at], value, if (at < t.len) t[at + 2 ..] else "" }) |part| {
        const k = @min(part.len, room - n);
        @memcpy(out[n..][0..k], part[0..k]);
        n += k;
    }
    // never cut a UTF-8 sequence in half
    var trimmed: u8 = 0;
    while (n > 0 and trimmed < 4 and !std.unicode.utf8ValidateSlice(out[0..n])) : (trimmed += 1) n -= 1;
    out[n] = 0;
    return out[0..n :0];
}

test "every string exists in all six languages and is valid UTF-8" {
    for (std.enums.values(Str)) |s| {
        for (std.enums.values(Lang)) |l| {
            const t = tr(l, s);
            try std.testing.expect(t.len > 0);
            try std.testing.expect(std.unicode.utf8ValidateSlice(t));
        }
    }
}

test "placeholders appear exactly where a value is substituted" {
    for (std.enums.values(Lang)) |l| {
        for ([_]Str{ .w_bar_d, .shortcut_busy }) |s| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tr(l, s), "%s"));
    }
    for (std.enums.values(Str)) |s| {
        if (s == .w_bar_d or s == .shortcut_busy) continue;
        for (std.enums.values(Lang)) |l| try std.testing.expect(std.mem.indexOf(u8, tr(l, s), "%s") == null);
    }
}

test "substitution is bounded and never splits a character" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Press ⌥ Space from any app.", fmt(.en, .w_bar_d, "⌥ Space", &buf));
    var tiny: [9]u8 = undefined;
    const cut = fmt(.en, .w_bar_d, "⌥ Space", &tiny);
    try std.testing.expect(cut.len < tiny.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "translations are real: the languages are not copies of English" {
    var same: usize = 0;
    for (std.enums.values(Str)) |s| {
        if (std.mem.eql(u8, tr(.en, s), tr(.de, s))) same += 1;
    }
    try std.testing.expect(same < 12);
}
