//+------------------------------------------------------------------+
//| CR_PLHub_Pusher.mq5                                              |
//| Dream AI Games by CR — DatBot P/L Hub                            |
//| Sends this account's P/L (today + daily history) and, optionally,|
//| the Forex Factory weekly calendar to Firebase Realtime Database. |
//| Attach to ONE chart per MT5 account. Does not trade.             |
//+------------------------------------------------------------------+
#property copyright "Dream AI Games by CR"
#property version   "1.04"
#property description "DatBot P/L Hub pusher: account P/L + Forex Factory news -> Firebase, DatBot control -> CR_TG_Pro_EA"

input string FirebaseURL   = "https://YOUR-PROJECT-default-rtdb.firebaseio.com"; // Firebase RTDB URL
input string RoomKey       = "";        // Room key (blank = shared key of this VPS, created automatically)
input string FirebaseAuth  = "";        // Database secret (optional, not needed with a room key)
input string AccountLabel  = "Exness";  // Name shown in DatBot
input int    TZOffsetHours = -8;        // Day boundary: California -8 (PST) / -7 (PDT), Thailand +7
input int    PushSeconds   = 30;        // How often to send account data
input int    HistoryDays   = 62;        // Days of daily P/L history to send
input bool   PushNews      = false;     // true on ONE terminal only
input int    NewsMinutes   = 60;        // How often to fetch Forex Factory (keep >= 30)

#define FF_URL "https://nfs.faireconomy.media/ff_calendar_thisweek.json"

string   gKey, gRoom = "";
#define ROOM_FILE "datbot_plhub_room.txt"
datetime gLastHist = 0, gLastNews = 0, gLastCurve = 0;
string   gCurve = "";
int      gCurveDay = -1, gCurveN = 0;

//--- time helpers ------------------------------------------------------
long     SrvOffset()                { long d=(long)(TimeTradeServer()-TimeGMT()); return (long)MathRound(d/1800.0)*1800; }
datetime LocalNow()                 { return (datetime)(TimeGMT()+TZOffsetHours*3600); }
datetime DayStart(datetime t)       { return (datetime)(t-(t%86400)); }
datetime LocalToSrv(datetime loc)   { return (datetime)(loc-TZOffsetHours*3600+SrvOffset()); }
datetime SrvToLocal(datetime srv)   { return (datetime)(srv-SrvOffset()+TZOffsetHours*3600); }
string   DKey(datetime t)           { string s=TimeToString(t,TIME_DATE); StringReplace(s,".","-"); return s; }

string Esc(string s){ StringReplace(s,"\\","\\\\"); StringReplace(s,"\"","\\\""); return s; }

//--- HTTP --------------------------------------------------------------
string FB(string path, string method)
{
   string u=FirebaseURL;
   while(StringLen(u)>0 && StringSubstr(u,StringLen(u)-1)=="/") u=StringSubstr(u,0,StringLen(u)-1);
   u += "/plbot/"+gRoom+"/"+path+".json?x-http-method-override="+method;
   if(FirebaseAuth!="") u += "&auth="+FirebaseAuth;
   return u;
}

int Http(string method,string url,string body,string &resp)
{
   char data[],res[]; string rh;
   string hdr="Content-Type: application/json\r\nUser-Agent: Mozilla/5.0 (CR DatBot)\r\n";
   if(body!="")
   {
      StringToCharArray(body,data,0,WHOLE_ARRAY,CP_UTF8);
      if(ArraySize(data)>0) ArrayResize(data,ArraySize(data)-1);   // drop trailing \0
   }
   ResetLastError();
   int code=WebRequest(method,url,hdr,10000,data,res,rh);
   if(code==-1)
      PrintFormat("WebRequest error %d. Add the URL in Tools > Options > Expert Advisors: %s",GetLastError(),url);
   resp=CharArrayToString(res,0,WHOLE_ARRAY,CP_UTF8);
   return code;
}

bool Send(string path,string method,string json)
{
   string resp;
   int code=Http("POST",FB(path,method),json,resp);   // method override = works with any WebRequest build
   if(code!=200){ PrintFormat("Firebase %s %s -> %d %s",method,path,code,StringSubstr(resp,0,200)); return false; }
   return true;
}

//--- room key: one long random key shared by every terminal on this computer (Common\Files)
string ReadRoomFile()
{
   int h=FileOpen(ROOM_FILE,FILE_READ|FILE_TXT|FILE_ANSI|FILE_COMMON|FILE_SHARE_READ);
   if(h==INVALID_HANDLE) return "";
   string k=FileReadString(h); FileClose(h);
   StringTrimLeft(k); StringTrimRight(k); return k;
}
string MakeRoom()
{
   string cs="ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789", k="";
   MathSrand((int)(GetMicrosecondCount()^(ulong)TimeLocal()^(ulong)AccountInfoInteger(ACCOUNT_LOGIN)));
   for(int i=0;i<32;i++) k+=StringSubstr(cs,MathRand()%StringLen(cs),1);
   return k;
}
string GetRoom()
{
   if(StringLen(RoomKey)>=24) return RoomKey;
   string k=ReadRoomFile();
   if(StringLen(k)>=24) return k;
   int h=FileOpen(ROOM_FILE,FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_COMMON);
   if(h!=INVALID_HANDLE){ FileWriteString(h,MakeRoom()); FileClose(h); }
   return ReadRoomFile();
}

//--- DatBot control: Firebase plbot/control/<login> -> terminal global variables read by CR_TG_Pro_EA (v1.05+)
double gCtlTs = 0;
string GVP(){ return "DBTG_"+gKey+"_"; }
double JD(string j,string k){ int p=StringFind(j,"\""+k+"\":"); if(p<0) return -1; return StringToDouble(StringSubstr(j,p+StringLen(k)+3,32)); }
bool   JB(string j,string k,bool def){ int p=StringFind(j,"\""+k+"\":"); if(p<0) return def; return StringSubstr(j,p+StringLen(k)+3,4)=="true"; }

void PullControl()
{
   string resp;
   int code=Http("GET",FB("control/"+gKey,"GET"),"",resp);
   if(code!=200){ PrintFormat("Firebase GET control/%s -> %d %s",gKey,code,StringSubstr(resp,0,120)); return; }
   if(StringFind(resp,"\"ts\"")<0) return;                  // nothing set from the web yet
   double ts=JD(resp,"ts"); if(ts<=0 || ts==gCtlTs) return;
   gCtlTs=ts;
   double lot=JD(resp,"lot");
   int c=StringFind(resp,"\"ch\":"); string ch=(c>=0)?StringSubstr(resp,c):"";
   string p=GVP();
   if(lot>0) GlobalVariableSet(p+"LOT",lot);
   GlobalVariableSet(p+"ON", JB(resp,"ea",true)?1:0);
   GlobalVariableSet(p+"CH1",JB(ch,"HAMZA",true)?1:0);
   GlobalVariableSet(p+"CH2",JB(ch,"VIP",true)?1:0);
   GlobalVariableSet(p+"CH3",JB(ch,"FREE",true)?1:0);
   GlobalVariableSet(p+"CH4",JB(ch,"AFRAZ",true)?1:0);
   GlobalVariableSet(p+"CH5",JB(ch,"EXPERT",true)?1:0);
   GlobalVariableSet(p+"TS",ts);                              // set last: TG Pro applies when TS changes
   PrintFormat("DatBot control received: lot %.2f, EA %s",lot,JB(resp,"ea",true)?"on":"off");
}

string CtlApplied()
{
   string p=GVP();
   if(!GlobalVariableCheck(p+"TS") || !GlobalVariableCheck(p+"ACK") || GlobalVariableGet(p+"ACK")!=GlobalVariableGet(p+"TS")) return "null";
   return StringFormat("{\"lot\":%.2f,\"ea\":%s,\"ts\":%.0f,\"ch\":{\"HAMZA\":%s,\"VIP\":%s,\"FREE\":%s,\"AFRAZ\":%s,\"EXPERT\":%s}}",
      GlobalVariableGet(p+"LOT"),GlobalVariableGet(p+"ON")!=0?"true":"false",GlobalVariableGet(p+"TS"),
      GlobalVariableGet(p+"CH1")!=0?"true":"false",GlobalVariableGet(p+"CH2")!=0?"true":"false",GlobalVariableGet(p+"CH3")!=0?"true":"false",
      GlobalVariableGet(p+"CH4")!=0?"true":"false",GlobalVariableGet(p+"CH5")!=0?"true":"false");
}

//--- deal statistics per local day ------------------------------------
void Collect(datetime firstDay,int nDays,double &pl[],int &tr[],int &wn[],int &ls[],double &wa[],double &la[])
{
   ArrayResize(pl,nDays); ArrayInitialize(pl,0);
   ArrayResize(tr,nDays); ArrayInitialize(tr,0);
   ArrayResize(wn,nDays); ArrayInitialize(wn,0);
   ArrayResize(ls,nDays); ArrayInitialize(ls,0);
   ArrayResize(wa,nDays); ArrayInitialize(wa,0);
   ArrayResize(la,nDays); ArrayInitialize(la,0);
   if(!HistorySelect(LocalToSrv(firstDay)-3600,TimeTradeServer()+86400)) return;
   int n=HistoryDealsTotal();
   for(int i=0;i<n;i++)
   {
      ulong t=HistoryDealGetTicket(i); if(t==0) continue;
      long type=HistoryDealGetInteger(t,DEAL_TYPE);
      if(type!=DEAL_TYPE_BUY && type!=DEAL_TYPE_SELL) continue;      // skip balance/deposit/credit rows
      datetime loc=SrvToLocal((datetime)HistoryDealGetInteger(t,DEAL_TIME));
      int d=(int)((DayStart(loc)-firstDay)/86400);
      if(d<0 || d>=nDays) continue;
      double net=HistoryDealGetDouble(t,DEAL_PROFIT)+HistoryDealGetDouble(t,DEAL_SWAP)
                +HistoryDealGetDouble(t,DEAL_COMMISSION)+HistoryDealGetDouble(t,DEAL_FEE);
      pl[d]+=net;
      long en=HistoryDealGetInteger(t,DEAL_ENTRY);
      if(en==DEAL_ENTRY_OUT || en==DEAL_ENTRY_INOUT || en==DEAL_ENTRY_OUT_BY)
      {
         tr[d]++;
         if(net>=0){ wn[d]++; wa[d]+=net; } else { ls[d]++; la[d]+=-net; }
      }
   }
}

//--- main push ----------------------------------------------------------
void PushAccount()
{
   datetime loc=LocalNow(), today=DayStart(loc);
   bool full=(gLastHist==0 || TimeLocal()-gLastHist>=900);           // whole history every 15 min
   int nd=full?MathMax(1,HistoryDays):1;
   datetime first=(datetime)(today-(nd-1)*86400);
   double pl[],wa[],la[]; int tr[],wn[],ls[];
   Collect(first,nd,pl,tr,wn,ls,wa,la);
   int ti=nd-1;

   double bal=AccountInfoDouble(ACCOUNT_BALANCE), eq=AccountInfoDouble(ACCOUNT_EQUITY), flo=AccountInfoDouble(ACCOUNT_PROFIT);
   int pos=PositionsTotal(); double lots=0;
   for(int i=0;i<pos;i++){ ulong tk=PositionGetTicket(i); if(tk>0) lots+=PositionGetDouble(POSITION_VOLUME); }
   double dayPL=pl[ti]+flo, startBal=bal-pl[ti];
   double pct=(startBal>0)?dayPL/startBal*100.0:0;

   //--- equity curve for today, one point every 5 minutes
   int dn=(int)(today/86400);
   if(dn!=gCurveDay){ gCurveDay=dn; gCurve=""; gCurveN=0; gLastCurve=0; }
   if(gLastCurve==0 || TimeLocal()-gLastCurve>=300)
   {
      gLastCurve=TimeLocal();
      int m=(int)((loc-today)/60);
      gCurve+=(gCurveN>0?",":"")+StringFormat("[%d,%.2f]",m,eq);
      gCurveN++;
   }

   string js=StringFormat(
      "{\"label\":\"%s\",\"login\":\"%s\",\"broker\":\"%s\",\"server\":\"%s\",\"currency\":\"%s\","
      "\"balance\":%.2f,\"equity\":%.2f,\"floating\":%.2f,\"dayPL\":%.2f,\"dayPct\":%.3f,\"realized\":%.2f,"
      "\"positions\":%d,\"lots\":%.2f,\"trades\":%d,\"wins\":%d,\"losses\":%d,\"day\":\"%s\",\"updated\":%I64d,\"ctlApplied\":%s,\"curve\":[%s]}",
      Esc(AccountLabel),gKey,Esc(AccountInfoString(ACCOUNT_COMPANY)),Esc(AccountInfoString(ACCOUNT_SERVER)),AccountInfoString(ACCOUNT_CURRENCY),
      bal,eq,flo,dayPL,pct,pl[ti],pos,lots,tr[ti],wn[ti],ls[ti],DKey(today),(long)TimeGMT()*1000,CtlApplied(),gCurve);
   Send("accounts/"+gKey,"PUT",js);

   //--- daily history (PATCH = only the listed days change)
   string dj="{";
   for(int d=0;d<nd;d++)
   {
      if(tr[d]==0 && pl[d]==0 && d!=ti) continue;
      if(StringLen(dj)>1) dj+=",";
      dj+=StringFormat("\"%s\":{\"pl\":%.2f,\"t\":%d,\"w\":%d,\"l\":%d,\"wa\":%.2f,\"la\":%.2f}",
                       DKey((datetime)(first+d*86400)),pl[d],tr[d],wn[d],ls[d],wa[d],la[d]);
   }
   dj+="}";
   if(Send("daily/"+gKey,"PATCH",dj) && full) gLastHist=TimeLocal();
}

void PushNewsFeed()
{
   string raw;
   int code=Http("GET",FF_URL,"",raw);
   if(code!=200 || StringLen(raw)<5 || StringGetCharacter(raw,0)!='['){ PrintFormat("Forex Factory feed -> %d",code); gLastNews=TimeLocal()-NewsMinutes*60+600; return; }
   MqlDateTime t; datetime loc=LocalNow(); TimeToStruct(loc,t);
   string wk=DKey((datetime)(DayStart(loc)-t.day_of_week*86400));       // Sunday of this week
   // Wait the full NewsMinutes before the next fetch even if Firebase rejects the write,
   // so a Firebase problem (e.g. missing secret) never hammers Forex Factory into a 429.
   gLastNews=TimeLocal();
   if(Send("newsweeks/"+wk,"PUT",raw))
      Send("newsmeta","PUT",StringFormat("{\"fetched\":%I64d,\"week\":\"%s\"}",(long)TimeGMT()*1000,wk));
}

//--- events -------------------------------------------------------------
int OnInit()
{
   if(StringFind(FirebaseURL,"YOUR-PROJECT")>=0){ Alert("CR_PLHub_Pusher: set FirebaseURL first"); return INIT_PARAMETERS_INCORRECT; }
   gKey=IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN));
   gRoom=GetRoom();
   if(StringLen(gRoom)<24){ Alert("CR_PLHub_Pusher: room key must be at least 24 characters"); return INIT_PARAMETERS_INCORRECT; }
   PrintFormat("DatBot room key (paste into the P/L Hub settings, keep it private): %s",gRoom);
   gLastNews=0; gLastHist=0;   // fetch news / full history right away after inputs change (e.g. secret added)
   EventSetTimer(MathMax(10,PushSeconds));
   OnTimer();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason){ EventKillTimer(); }

void OnTimer()
{
   if(AccountInfoInteger(ACCOUNT_LOGIN)==0) return;
   PullControl();
   PushAccount();
   if(PushNews && (gLastNews==0 || TimeLocal()-gLastNews>=MathMax(30,NewsMinutes)*60)) PushNewsFeed();
}
//+------------------------------------------------------------------+
