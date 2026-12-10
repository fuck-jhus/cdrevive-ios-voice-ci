extern void CDRTeamVoiceStart(void);

__attribute__((constructor, used))
static void start_team_voice(void) {
    CDRTeamVoiceStart();
}
