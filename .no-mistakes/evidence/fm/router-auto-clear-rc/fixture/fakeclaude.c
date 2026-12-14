/* Disposable stand-in for the `claude` CLI used only by the live test driver.
   auth status: prints authMethod from $CLAUDE_CONFIG_DIR/authmethod.
   otherwise: logs start (pid, cwd, env, argv) to ./fake.log in its cwd, runs
   $FAKE_CHILD under sh if set, exits on SIGINT unless ./ignore-int exists. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
static void lg(const char *m){FILE*f=fopen("fake.log","a");if(f){fprintf(f,"%s pid=%d\n",m,getpid());fclose(f);}}
static void onint(int s){(void)s; if(access("ignore-int",F_OK)==0){lg("INT-ignored");return;} lg("got-INT-exiting"); _exit(0);}
static void onterm(int s){(void)s; if(access("ignore-int",F_OK)==0){lg("TERM-ignored");return;} lg("got-TERM-exiting"); _exit(0);}
int main(int argc,char**argv){
  if(argc>2&&!strcmp(argv[1],"auth")){const char*c=getenv("CLAUDE_CONFIG_DIR");char p[4096],b[256]="none";
    if(c){snprintf(p,sizeof p,"%s/authmethod",c);FILE*f=fopen(p,"r");if(f){if(fgets(b,sizeof b,f))b[strcspn(b,"\n")]=0;fclose(f);}}
    printf("{\"loggedIn\": true, \"authMethod\": \"%s\"}\n",b);return 0;}
  char cwd[4096];getcwd(cwd,sizeof cwd);
  FILE*f=fopen("fake.log","a");
  if(f){fprintf(f,"start pid=%d ppid=%d cwd=%s CLAUDE_CONFIG_DIR=%s FOO=%s BAR=%s CLAUDECODE=%s argv=",getpid(),getppid(),cwd,
    getenv("CLAUDE_CONFIG_DIR")?getenv("CLAUDE_CONFIG_DIR"):"<unset>",getenv("FOO")?getenv("FOO"):"<unset>",
    getenv("BAR")?getenv("BAR"):"<unset>",getenv("CLAUDECODE")?getenv("CLAUDECODE"):"<unset>");
    for(int i=0;i<argc;i++)fprintf(f,"%s%s",i?" ":"",argv[i]);fprintf(f,"\n");fclose(f);}
  signal(SIGINT,onint);signal(SIGTERM,onterm);
  const char*ch=getenv("FAKE_CHILD"); if(ch&&*ch){ if(fork()==0){ unsetenv("FAKE_CHILD"); execl("/bin/sh","sh","-c",ch,(char*)0);_exit(127);} }
  for(;;)pause();
}
