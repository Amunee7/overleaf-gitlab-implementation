def run(final Object... args) {
    def (username, attributes, logger, properties, appContext) = args
    def role = (username ==~ /^[0-9].*/) ? "student" : "staff"
    def local = username.split('@')[0]
    logger.info("Przypisano role [{}] dla uzytkownika [{}]", role, username)
    return [
        role: [role],
        email: [username],
        preferred_username: [local],
        name: [local],
        given_name: [local],
        family_name: ["Test"]
    ]
}
