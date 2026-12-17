import Foundation
import MediaPlayer
import AVFoundation
import CoreLocation
import UIKit

/// 零操作自动同步：音乐（系统正在播放 / 网易云分享）、天气（按手机定位取实时天气）。
/// 所有数据直接推给圆屏，App 不需要音乐/天气/胎压的手填界面。
// ---- 繁体→简体转换（歌词来自 lrclib，港台歌常返回繁体）----
// 映射表源自 OpenCC TSCharacters，3221 对，一对多取首选；static 懒加载全 App 只建一次。
private enum T2S {
    static let pairs: String =
        "㑯㑔㑳㑇㑶㐹㓨刾㗲𠵾㘚㘎㜄㚯㜏㛣㜢𡞱㠏㟆㠣𫵷㥮㤘㩜㨫㩳㧐㩵擜㺏𤠋䁪𥇢䁻䀥䃮鿎䊷䌶"
      + "䋙䌺䋚䌻䋹䌿䋻䌾䍦䍠䎱䎬䓣𬜯䙡䙌䜀䜧䝼䞍䡵𫟦䥇䦂䥑鿏䥕𬭯䥱䥾䦛䦶䦟䦷䧢𨸟䮄𫠊䯀䯅"
      + "䰾鲃䱷䲣䱽䲝䲁鳚䲘鳤䴉鹮丟丢並并乾干亂乱亙亘亞亚佇伫佈布佔占併并來来侖仑侶侣侷局"
      + "俁俣係系俔伣俠侠俥伡俬私倀伥倆俩倈俫倉仓個个們们倖幸倫伦倲㑈偉伟偑㐽側侧偵侦偽伪"
      + "傌㐷傑杰傖伧傘伞備备傢家傭佣傯偬傳传傴伛債债傷伤傾倾僂偻僅仅僉佥僑侨僕仆僞伪僤𫢸"
      + "僥侥僨偾僱雇價价儀仪儁俊儂侬億亿儈侩儉俭儎傤儐傧儔俦儕侪儘尽償偿優优儲储儷俪儸㑩"
      + "儺傩儻傥儼俨兇凶兌兑兒儿兗兖內内兩两冊册冑胄冪幂凈净凍冻凜凛凱凯別别刪删剄刭則则"
      + "剋克剎刹剗刬剛刚剝剥剮剐剴剀創创剷铲劃划劄札劇剧劉刘劊刽劌刿劍剑劏㓥劑剂劚㔉勁劲"
      + "動动務务勛勋勝胜勞劳勢势勣𪟝勩勚勱劢勳勋勵励勸劝勻匀匭匦匯汇匱匮區区協协卹恤卻却"
      + "卽即厙厍厠厕厤历厭厌厲厉厴厣參参叄叁叢丛吒咤吳吴吶呐呂吕咼呙員员唄呗唸念問问啓启"
      + "啞哑啟启啢唡喎㖞喚唤喪丧喫吃喬乔單单喲哟嗆呛嗇啬嗊唝嗎吗嗚呜嗩唢嗰𠮶嗶哔嘆叹嘍喽"
      + "嘓啯嘔呕嘖啧嘗尝嘜唛嘩哗嘮唠嘯啸嘰叽嘵哓嘸呒嘽啴噁恶噓嘘噚㖊噝咝噠哒噥哝噦哕噯嗳"
      + "噲哙噴喷噸吨噹当嚀咛嚇吓嚌哜嚐尝嚕噜嚙啮嚥咽嚦呖嚧𠰷嚨咙嚮向嚲亸嚳喾嚴严嚶嘤囀啭"
      + "囁嗫囂嚣囅冁囈呓囉啰囌苏囑嘱囪囱圇囵國国圍围園园圓圆圖图團团垻坝埡垭埨𫭢埰采執执"
      + "堅坚堊垩堖垴堝埚堯尧報报場场塊块塋茔塏垲塒埘塗涂塚冢塢坞塤埙塵尘塸𫭟塹堑塿𪣻墊垫"
      + "墜坠墠𫮃墮堕墰坛墳坟墶垯墻墙墾垦壇坛壋垱壎埙壓压壗𡋤壘垒壙圹壚垆壜坛壞坏壟垄壠垅"
      + "壢坜壩坝壪塆壯壮壺壶壼壸壽寿夠够夢梦夥伙夾夹奐奂奧奥奩奁奪夺奬奖奮奋奼姹妝妆姍姗"
      + "姦奸娙𫰛娛娱婁娄婦妇婭娅媧娲媯妫媰㛀媼媪媽妈嫋袅嫗妪嫵妩嫺娴嫻娴嫿婳嬀妫嬃媭嬈娆"
      + "嬋婵嬌娇嬙嫱嬡嫒嬤嬷嬪嫔嬰婴嬸婶孃娘孋㛤孌娈孫孙學学孻𡥧孿孪宮宫寀采寢寝實实寧宁"
      + "審审寫写寬宽寵宠寶宝將将專专尋寻對对導导尷尴屆届屍尸屓屃屜屉屢屡層层屨屦屬属岡冈"
      + "峯峰峴岘島岛峽峡崍崃崑昆崗岗崙仑崢峥崬岽嵐岚嵗岁嵽𫶇嵾㟥嶁嵝嶄崭嶇岖嶔嵚嶗崂嶠峤"
      + "嶢峣嶧峄嶨峃嶮崄嶸嵘嶺岭嶼屿嶽岳巋岿巒峦巔巅巖岩巘𪩘巰巯巹卺帥帅師师帳帐帶带幀帧"
      + "幃帏幓㡎幗帼幘帻幟帜幣币幫帮幬帱幷并幹干幾几庫库廁厕廂厢廄厩廈厦廎庼廕荫廚厨廝厮"
      + "廞𫷷廟庙廠厂廡庑廢废廣广廩廪廬庐廳厅弒弑弔吊弳弪張张強强彄𫸩彆别彈弹彌弥彎弯彔录"
      + "彙汇彠彟彥彦彫雕彲彨彿佛後后徑径從从徠徕復复徵征徹彻恆恒恥耻悅悦悞悮悵怅悶闷悽凄"
      + "惡恶惱恼惲恽惻恻愛爱愜惬愨悫愴怆愷恺愾忾慄栗態态慍愠慘惨慚惭慟恸慣惯慤悫慪怄慫怂"
      + "慮虑慳悭慶庆慺㥪慼戚慾欲憂忧憊惫憐怜憑凭憒愦憖慭憚惮憤愤憫悯憮怃憲宪憶忆懇恳應应"
      + "懌怿懍懔懞蒙懟怼懣懑懤㤽懨恹懲惩懶懒懷怀懸悬懺忏懼惧懾慑戀恋戇戆戔戋戧戗戩戬戰战"
      + "戱戯戲戏戶户扞捍拋抛拚拼挩捝挱挲挾挟捨舍捫扪捱挨捲卷掃扫掄抡掆㧏掗挜掙挣掛挂採采"
      + "揀拣揚扬換换揮挥揯搄損损搖摇搗捣搧扇搵揾搶抢摑掴摜掼摟搂摯挚摳抠摶抟摺折摻掺撈捞"
      + "撏挦撐撑撓挠撝㧑撟挢撣掸撥拨撫抚撲扑撳揿撻挞撾挝撿捡擁拥擄掳擇择擊击擋挡擓㧟擔担"
      + "據据擠挤擡抬擣捣擬拟擯摈擰拧擱搁擲掷擴扩擷撷擺摆擻擞擼撸擽㧰擾扰攄摅攆撵攏拢攔拦"
      + "攖撄攙搀攛撺攜携攝摄攢攒攣挛攤摊攪搅攬揽敎教敓敚敗败敘叙敵敌數数斂敛斃毙斆敩斕斓"
      + "斬斩斷断於于旂旗旣既昇升時时晉晋晛𬀪晝昼暈晕暉晖暐𬀩暘旸暢畅暫暂曄晔曆历曇昙曉晓"
      + "曏向曖暧曠旷曥𣆐曨昽曬晒書书會会朥𦛨朧胧朮术東东枴拐柵栅柺拐査查桱𣐕桿杆梔栀梘枧"
      + "梜𬂩條条梟枭梲棁棄弃棊棋棖枨棗枣棟栋棡㭎棧栈棲栖棶梾椏桠椲㭏楊杨楓枫楨桢業业極极"
      + "榘矩榦干榪杩榮荣榲榅榿桤構构槍枪槓杠槤梿槧椠槨椁槮椮槳桨槶椢槼椝樁桩樂乐樅枞樑梁"
      + "樓楼標标樞枢樢㭤樣样樧榝樫㭴樳桪樸朴樹树樺桦樿椫橈桡橋桥機机橢椭橫横橯𣓿檁檩檉柽"
      + "檔档檜桧檟槚檢检檣樯檮梼檯台檳槟檸柠檻槛櫃柜櫍𬃊櫓橹櫚榈櫛栉櫝椟櫞橼櫟栎櫥橱櫧槠"
      + "櫨栌櫪枥櫫橥櫬榇櫱蘖櫳栊櫸榉櫻樱欄栏欅榉權权欏椤欒栾欓𣗋欖榄欞棂欽钦歎叹歐欧歟欤"
      + "歡欢歲岁歷历歸归歿殁殘残殞殒殤殇殨㱮殫殚殭僵殮殓殯殡殰㱩殲歼殺杀殻壳殼壳毀毁毆殴"
      + "毿毵氂牦氈毡氌氇氣气氫氢氬氩氳氲氾泛汎泛汙污決决沒没沖冲況况泝溯洩泄洶汹浹浃浿𬇙"
      + "涇泾涗涚涼凉淒凄淚泪淥渌淨净淩凌淪沦淵渊淶涞淺浅渙涣減减渢沨渦涡測测渾浑湊凑湋𣲗"
      + "湞浈湧涌湯汤溈沩準准溝沟溫温溮浉溳涢溼湿滄沧滅灭滌涤滎荥滙汇滬沪滯滞滲渗滷卤滸浒"
      + "滻浐滾滚滿满漁渔漊溇漍𬇹漚沤漢汉漣涟漬渍漲涨漵溆漸渐漿浆潁颍潑泼潔洁潕𣲘潙沩潚㴋"
      + "潛潜潤润潯浔潰溃潷滗潿涠澀涩澆浇澇涝澐沄澗涧澠渑澤泽澦滪澩泶澫𬇕澮浍澱淀澾㳠濁浊"
      + "濃浓濄㳡濆𣸣濕湿濘泞濚溁濛蒙濜浕濟济濤涛濧㳔濫滥濰潍濱滨濺溅濼泺濾滤瀂澛瀅滢瀆渎"
      + "瀇㲿瀉泻瀋沈瀏浏瀕濒瀘泸瀝沥瀟潇瀠潆瀦潴瀧泷瀨濑瀰弥瀲潋瀾澜灃沣灄滠灑洒灒𪷽灕漓"
      + "灘滩灙𣺼灝灏灡㳕灣湾灤滦灧滟灩滟災灾為为烏乌烴烃無无煉炼煒炜煙烟煢茕煥焕煩烦煬炀"
      + "煱㶽熅煴熒荧熗炝熰𬉼熱热熲颎熾炽燀𬊤燁烨燈灯燉炖燒烧燖𬊈燙烫燜焖營营燦灿燬毁燭烛"
      + "燴烩燶㶶燻熏燼烬燾焘爍烁爐炉爛烂爭争爲为爺爷爾尔牀床牆墙牘牍牴抵牽牵犖荦犛牦犢犊"
      + "犧牺狀状狹狭狽狈猙狰猶犹猻狲獁犸獃呆獄狱獅狮獎奖獨独獪狯獫猃獮狝獰狞獱㺍獲获獵猎"
      + "獷犷獸兽獺獭獻献獼猕玀猡現现琱雕琺珐琿珲瑋玮瑒玚瑣琐瑤瑶瑩莹瑪玛瑲玱璉琏璊𫞩璕𬍤"
      + "璗𬍡璡琎璣玑璦瑷璫珰璯㻅環环璵玙璸瑸璽玺璿璇瓅𬍛瓊琼瓏珑瓔璎瓚瓒瓛𤩽甌瓯甕瓮產产"
      + "産产畝亩畢毕畫画異异畵画當当疇畴疊叠痙痉痠酸痾疴瘂痖瘋疯瘍疡瘓痪瘞瘗瘡疮瘧疟瘮瘆"
      + "瘲疭瘺瘘瘻瘘療疗癆痨癇痫癉瘅癒愈癘疠癟瘪癡痴癢痒癤疖癥症癧疬癩癞癬癣癭瘿癮瘾癰痈"
      + "癱瘫癲癫發发皁皂皚皑皰疱皸皲皺皱盃杯盜盗盞盏盡尽監监盤盘盧卢盪荡眞真眥眦眾众睍𪾢"
      + "睏困睜睁睞睐瞘眍瞜䁖瞞瞒瞶瞆瞼睑矇蒙矓眬矚瞩矯矫硃朱硜硁硤硖硨砗硯砚碕埼碩硕碭砀"
      + "碸砜確确碼码碽䂵磑硙磚砖磠硵磣碜磧碛磯矶磽硗磾䃅礄硚礎础礐𬒈礙碍礦矿礪砺礫砾礬矾"
      + "礱砻祕秘祿禄禍祸禎祯禕祎禡祃禦御禪禅禮礼禰祢禱祷禿秃秈籼稅税稈秆稏䅉稜棱稟禀種种"
      + "稱称穀谷穇䅟穌稣積积穎颖穠秾穡穑穢秽穩稳穫获穭穞窩窝窪洼窮穷窯窑窵窎窶窭窺窥竄窜"
      + "竅窍竇窦竈灶竊窃竪竖競竞筆笔筍笋筧笕筴䇲箇个箋笺箏筝箚札節节範范築筑篋箧篔筼篠筿"
      + "篢𬕂篤笃篩筛篳筚篸𥮾簀箦簍篓簑蓑簞箪簡简簣篑簫箫簹筜簽签簾帘籃篮籅𥫣籌筹籔䉤籙箓"
      + "籛篯籜箨籟籁籠笼籤签籩笾籪簖籬篱籮箩籲吁粵粤糉粽糝糁糞粪糧粮糰团糲粝糴籴糶粜糹纟"
      + "糾纠紀纪紂纣紃𬘓約约紅红紆纡紇纥紈纨紉纫紋纹納纳紐纽紓纾純纯紕纰紖纼紗纱紘纮紙纸"
      + "級级紛纷紜纭紝纴紞𬘘紡纺紬䌷紮扎細细紱绂紲绁紳绅紵纻紹绍紺绀紼绋紿绐絀绌終终絃弦"
      + "組组絅䌹絆绊絎绗結结絕绝絛绦絝绔絞绞絡络絢绚給给絨绒絪𬘡絰绖統统絲丝絳绛絶绝絹绢"
      + "絺𫄨綁绑綃绡綄𬘫綆绠綈绨綉绣綌绤綎𬘩綏绥綐䌼綑捆經经綖𫄧綜综綝𬘭綞缍綠绿綡𫟅綢绸"
      + "綣绻綧𬘯綪𬘬綫线綬绶維维綯绹綰绾綱纲網网綳绷綴缀綵彩綸纶綹绺綺绮綻绽綽绰綾绫綿绵"
      + "緄绲緇缁緊紧緋绯緑绿緒绪緓绬緔绱緗缃緘缄緙缂線线緝缉緞缎締缔緡缗緣缘緦缌編编緩缓"
      + "緬缅緯纬緱缑緲缈練练緶缏緹缇緻致緼缊縈萦縉缙縊缢縋缒縐绉縑缣縕缊縗缞縛缚縝缜縞缟"
      + "縟缛縣县縧绦縫缝縭缡縮缩縯𬙂縱纵縲缧縳䌸縴纤縵缦縶絷縷缕縹缥總总績绩繃绷繅缫繆缪"
      + "繒缯織织繕缮繚缭繞绕繡绣繢缋繩绳繪绘繫系繭茧繮缰繯缳繰缲繳缴繶𫄷繸䍁繹绎繻𦈡繼继"
      + "繽缤繾缱繿䍀纁𫄸纆𬙊纇颣纈缬纊纩續续纍累纏缠纓缨纔才纕𬙋纖纤纘缵纜缆缽钵罃䓨罈坛"
      + "罌罂罎坛罰罚罵骂罷罢羅罗羆罴羈羁羋芈羣群羥羟羨羡義义羶膻習习翫玩翬翚翹翘翽翙耬耧"
      + "耮耢聖圣聞闻聯联聰聪聲声聳耸聵聩聶聂職职聹聍聽听聾聋肅肃脅胁脈脉脛胫脣唇脩修脫脱"
      + "脹胀腎肾腖胨腡脶腦脑腫肿腳脚腸肠膃腽膕腘膚肤膞䏝膠胶膢𦝼膩腻膽胆膾脍膿脓臉脸臍脐"
      + "臏膑臘腊臚胪臟脏臠脔臢臜臥卧臨临臺台與与興兴舉举舊旧舖铺舘馆艙舱艤舣艦舰艫舻艱艰"
      + "艷艳芻刍苧苎茲兹荊荆莊庄莖茎莢荚莧苋華华菴庵菸烟萇苌萊莱萬万萴荝萵莴葉叶葒荭葤荮"
      + "葦苇葯药葷荤蒍𫇭蒐搜蒓莼蒔莳蒕蒀蒞莅蒼苍蓀荪蓆席蓋盖蓮莲蓯苁蓴莼蓽荜蔄𬜬蔔卜蔘参"
      + "蔞蒌蔣蒋蔥葱蔦茑蔭荫蔯𫈟蔿𫇭蕁荨蕆蒇蕎荞蕒荬蕓芸蕕莸蕘荛蕢蒉蕩荡蕪芜蕭萧蕷蓣薀蕰"
      + "薈荟薊蓟薌芗薑姜薔蔷薘荙薟莶薦荐薩萨薴苧薵䓓薹苔薺荠藍蓝藎荩藝艺藥药藪薮藭䓖藴蕴"
      + "藶苈藹蔼藺蔺蘀萚蘄蕲蘆芦蘇苏蘊蕴蘋苹蘚藓蘞蔹蘟𦻕蘢茏蘭兰蘺蓠蘿萝虆蔂虉𬟁處处虛虚"
      + "虜虏號号虧亏虯虬蛺蛱蛻蜕蜆蚬蝀𬟽蝕蚀蝟猬蝦虾蝨虱蝸蜗螄蛳螞蚂螢萤螮䗖螻蝼螿螀蟄蛰"
      + "蟈蝈蟎螨蟣虮蟬蝉蟯蛲蟲虫蟳𫊻蟶蛏蟻蚁蠁蚃蠅蝇蠆虿蠍蝎蠐蛴蠑蝾蠔蚝蠟蜡蠣蛎蠨蟏蠱蛊"
      + "蠶蚕蠻蛮衆众衊蔑術术衕同衚胡衛卫衝冲袞衮袷夹裊袅裏里補补裝装裡里製制複复褌裈褘袆"
      + "褲裤褳裢褸褛褻亵襀𫌀襇裥襉裥襏袯襖袄襝裣襠裆襤褴襪袜襬摆襯衬襲袭襴襕覈核見见覎觃"
      + "規规覓觅視视覘觇覡觋覥觍覦觎親亲覬觊覯觏覲觐覷觑覺觉覽览覿觌觀观觴觞觶觯觸触訁讠"
      + "訂订訃讣計计訊讯訌讧討讨訏𬣙訐讦訒讱訓训訕讪訖讫託托記记訛讹訝讶訟讼訢䜣訣诀訥讷"
      + "訩讻訪访設设許许訴诉訶诃診诊註注証证詀𧮪詁诂詆诋詎讵詐诈詒诒詔诏評评詖诐詗诇詘诎"
      + "詛诅詝𬣞詞词詠咏詡诩詢询詣诣試试詩诗詪𬣳詫诧詬诟詭诡詮诠詰诘話话該该詳详詵诜詷𫍣"
      + "詼诙詿诖誄诔誅诛誆诓誇夸誌志認认誑诳誒诶誕诞誘诱誚诮語语誠诚誡诫誣诬誤误誥诰誦诵"
      + "誨诲說说説说誰谁課课誶谇誹诽誼谊誾訚調调諂谄諄谆談谈諉诿請请諍诤諏诹諑诼諒谅諓𬣡"
      + "論论諗谂諛谀諜谍諝谞諞谝諟𬤊諡谥諢诨諤谔諦谛諧谐諫谏諭谕諮咨諱讳諲𬤇諳谙諴𫍯諶谌"
      + "諷讽諸诸諺谚諼谖諾诺謀谋謁谒謂谓謄誊謅诌謊谎謎谜謏𫍲謐谧謔谑謖谡謗谤謙谦謚谥講讲"
      + "謝谢謠谣謡谣謨谟謫谪謬谬謭谫謳讴謹谨謾谩譁哗證证譎谲譏讥譓𬤝譖谮識识譙谯譚谭譜谱"
      + "譞𫍽譟噪譫谵譭毁譯译議议譴谴護护譸诪譽誉譾谫讀读讅谉變变讋詟讌䜩讎雠讒谗讓让讕谰"
      + "讖谶讚赞讜谠讞谳谿溪豈岂豎竖豐丰豔艳豬猪豶豮貍狸貓猫貙䝙貝贝貞贞貟贠負负財财貢贡"
      + "貧贫貨货販贩貪贪貫贯責责貯贮貰贳貲赀貳贰貴贵貶贬買买貸贷貺贶費费貼贴貽贻貿贸賀贺"
      + "賁贲賂赂賃赁賄贿賅赅資资賈贾賊贼賑赈賒赊賓宾賕赇賙赒賚赉賜赐賞赏賠赔賡赓賢贤賣卖"
      + "賤贱賦赋賧赕質质賫赍賬账賭赌賰䞐賴赖賵赗賺赚賻赙購购賽赛賾赜贄贽贅赘贇赟贈赠贊赞"
      + "贋赝贍赡贏赢贐赆贓赃贔赑贖赎贗赝贛赣贜赃赬赪趕赶趙赵趨趋趲趱跡迹踐践踰逾踴踊蹌跄"
      + "蹕跸蹟迹蹠跖蹣蹒蹤踪蹺跷躂跶躉趸躊踌躋跻躍跃躎䟢躑踯躒跞躓踬躕蹰躚跹躡蹑躥蹿躦躜"
      + "躪躏軀躯車车軋轧軌轨軍军軏𫐄軑轪軒轩軔轫軛轭軝𬨂軟软軤轷軫轸軲轱軸轴軹轵軺轺軻轲"
      + "軼轶軾轼較较輄𨐈輅辂輇辁輈辀載载輊轾輋𪨶輒辄輓挽輔辅輕轻輗𫐐輛辆輜辎輝辉輞辋輟辍"
      + "輥辊輦辇輩辈輪轮輬辌輮𫐓輯辑輳辏輶𬨎輸输輻辐輼辒輾辗輿舆轀辒轂毂轄辖轅辕轆辘轉转"
      + "轍辙轎轿轔辚轟轰轡辔轢轹轤轳辦办辭辞辮辫辯辩農农迴回逕径這这連连週周進进遊游運运"
      + "過过達达違违遙遥遜逊遞递遠远遡溯適适遲迟遶绕遷迁選选遺遗遼辽邁迈還还邇迩邊边邏逻"
      + "邐逦郟郏郵邮鄆郓鄉乡鄒邹鄔邬鄖郧鄧邓鄩𬩽鄭郑鄰邻鄲郸鄳𫑡鄴邺鄶郐鄺邝酇酂酈郦醃腌"
      + "醖酝醜丑醞酝醟蒏醣糖醫医醬酱醱酦醲𬪩釀酿釁衅釃酾釅酽釋释釐厘釒钅釓钆釔钇釕钌釗钊"
      + "釘钉釙钋針针釣钓釤钐釦扣釧钏釩钒釴𬬩釵钗釷钍釹钕釺钎釾䥺釿𬬱鈀钯鈁钫鈃钘鈄钭鈅钥"
      + "鈇𫓧鈈钚鈉钠鈍钝鈎钩鈐钤鈑钣鈒钑鈔钞鈕钮鈞钧鈡钟鈣钙鈥钬鈦钛鈧钪鈮铌鈰铈鈳钶鈴铃"
      + "鈷钴鈸钹鈹铍鈺钰鈽钸鈾铀鈿钿鉀钾鉅巨鉆钻鉈铊鉉铉鉊𬬿鉋铇鉍铋鉑铂鉕钷鉗钳鉚铆鉛铅"
      + "鉝𫟷鉞钺鉢钵鉤钩鉥𬬸鉦钲鉧𬭁鉬钼鉭钽鉮𬬹鉳锫鉶铏鉷𫟹鉸铰鉺铒鉻铬鉿铪銀银銃铳銅铜"
      + "銈𫓯銍铚銑铣銓铨銖铢銘铭銚铫銛铦銜衔銠铑銣铷銥铱銦铟銨铵銩铥銪铕銫铯銬铐銱铞銳锐"
      + "銶𨱇銷销銹锈銻锑銼锉鋁铝鋃锒鋅锌鋇钡鋌铤鋏铗鋐𬭎鋒锋鋗𫓶鋙铻鋝锊鋟锓鋣铘鋤锄鋥锃"
      + "鋦锔鋨锇鋩铓鋪铺鋭锐鋮铖鋯锆鋰锂鋱铽鋶锍鋸锯鋹𬬮鋼钢錀𬬭錁锞錄录錆锖錇锫錈锩錏铔"
      + "錐锥錒锕錕锟錘锤錙锱錚铮錛锛錞𬭚錟锬錠锭錡锜錢钱錤𫓹錦锦錨锚錩锠錫锡錮锢錯错録录"
      + "錳锰錶表錸铼錼镎鍀锝鍁锨鍃锪鍅钫鍆钔鍇锴鍈锳鍊炼鍋锅鍍镀鍔锷鍘铡鍚钖鍛锻鍠锽鍤锸"
      + "鍥锲鍩锘鍬锹鍭𬭤鍰锾鍵键鍶锶鍺锗鍼针鍾钟鎂镁鎄锿鎇镅鎊镑鎌镰鎓𬭩鎔镕鎖锁鎘镉鎚锤"
      + "鎛镈鎝𨱏鎡镃鎢钨鎣蓥鎦镏鎧铠鎩铩鎪锼鎬镐鎭镇鎮镇鎰镒鎲镋鎳镍鎵镓鎶鿔鎸镌鎿镎鏃镞"
      + "鏇旋鏈链鏌镆鏍镙鏏𬭬鏐镠鏑镝鏗铿鏘锵鏜镗鏝镘鏞镛鏟铲鏡镜鏢镖鏤镂鏨錾鏰镚鏵铧鏷镤"
      + "鏹镪鏺䥽鏻𬭸鏽锈鐃铙鐄𨱑鐇𫔍鐋铴鐍𫔎鐏𨱔鐐镣鐒铹鐓镦鐔镡鐘钟鐙镫鐝镢鐠镨鐥䦅鐦锎"
      + "鐧锏鐨镄鐩𬭼鐫镌鐮镰鐯䦃鐲镯鐳镭鐵铁鐶镮鐸铎鐺铛鐽𫟼鐿镱鑄铸鑊镬鑌镔鑑鉴鑒鉴鑔镲"
      + "鑕锧鑞镴鑠铄鑣镳鑥镥鑪𬬻鑭镧鑰钥鑱镵鑲镶鑷镊鑹镩鑼锣鑽钻鑾銮鑿凿钁镢钂镋長长門门"
      + "閂闩閃闪閆闫閈闬閉闭開开閌闶閎闳閏闰閑闲閒闲間间閔闵閘闸閡阂閣阁閤合閥阀閨闺閩闽"
      + "閫阃閬阆閭闾閱阅閲阅閶阊閹阉閻阎閼阏閽阍閾阈閿阌闃阒闆板闇暗闈闱闉𬮱闊阔闋阕闌阑"
      + "闍阇闐阗闑𫔶闒阘闓闿闔阖闕阙闖闯關关闞阚闠阓闡阐闢辟闤阛闥闼陘陉陝陕陞升陣阵陰阴"
      + "陳陈陸陆陽阳隉陧隊队階阶隑𬮿隕陨際际隤𬯎隨随險险隮𬯀隯陦隱隐隴陇隸隶隻只雋隽雖虽"
      + "雙双雛雏雜杂雞鸡離离難难雲云電电霑沾霢霡霧雾霽霁靂雳靄霭靆叇靈灵靉叆靚靓靜静靝靔"
      + "靦腼靨靥鞏巩鞝绱鞦秋鞽鞒韁缰韃鞑韆千韉鞯韋韦韌韧韍韨韓韩韙韪韜韬韝鞲韞韫韻韵響响"
      + "頁页頂顶頃顷項项順顺頇顸須须頊顼頌颂頍𫠆頎颀頏颃預预頑顽頒颁頓顿頔𬱖頗颇領领頜颌"
      + "頠𬱟頡颉頤颐頦颏頫𫖯頭头頮颒頰颊頲颋頴颕頵𫖳頷颔頸颈頹颓頻频頽颓顆颗題题額额顎颚"
      + "顏颜顒颙顓颛顔颜顗𫖮願愿顙颡顛颠類类顢颟顥颢顧顾顫颤顬颥顯显顰颦顱颅顳颞顴颧風风"
      + "颭飐颮飑颯飒颱台颳刮颶飓颸飔颺飏颻飖颼飕飀飗飄飘飆飙飈飚飛飞飠饣飢饥飣饤飥饦飩饨"
      + "飪饪飫饫飭饬飯饭飱飧飲饮飴饴飼饲飽饱飾饰飿饳餃饺餄饸餅饼餈糍餉饷養养餌饵餎饹餏饻"
      + "餑饽餒馁餓饿餕馂餖饾餗𫗧餘余餚肴餛馄餜馃餞饯餡馅館馆餬糊餱糇餳饧餵喂餶馉餷馇餸𩠌"
      + "餺馎餼饩餾馏餿馊饁馌饃馍饅馒饈馐饉馑饊馓饋馈饌馔饑饥饒饶饗飨饘𫗴饜餍饞馋饢馕馬马"
      + "馭驭馮冯馱驮馳驰馴驯馹驲馼𫘜駁驳駃𫘝駉𬳶駐驻駑驽駒驹駓𬳵駔驵駕驾駘骀駙驸駛驶駝驼"
      + "駟驷駡骂駢骈駪𬳽駭骇駰骃駱骆駸骎駼𬳿駿骏騁骋騂骍騄𫘧騅骓騊𫘦騌骔騍骒騎骑騏骐騑𬴂"
      + "騖骛騙骗騞𬴃騠𫘨騤骙騧䯄騫骞騭骘騮骝騰腾騱𫘬騵𫘪騶驺騷骚騸骟騾骡驀蓦驁骜驂骖驃骠"
      + "驄骢驅驱驊骅驌骕驍骁驎𬴊驏骣驕骄驗验驚惊驛驿驟骤驢驴驤骧驥骥驦骦驪骊驫骉骯肮髏髅"
      + "髒脏體体髕髌髖髋髮发鬆松鬍胡鬚须鬢鬓鬥斗鬧闹鬨哄鬩阋鬮阄鬱郁鬹鬶魎魉魘魇魚鱼魛鱽"
      + "魟𫚉魢鱾魨鲀魯鲁魴鲂魷鱿魺鲄鮀𬶍鮁鲅鮃鲆鮆𫚖鮈𬶋鮊鲌鮋鲉鮍鲏鮎鲇鮐鲐鮑鲍鮒鲋鮓鲊"
      + "鮚鲒鮜鲘鮝鲞鮞鲕鮟𩽾鮠𬶏鮡𬶐鮣䲟鮦鲖鮪鲔鮫鲛鮭鲑鮮鲜鮳鲓鮶鲪鮸𩾃鮺鲝鯀鲧鯁鲠鯇鲩"
      + "鯉鲤鯊鲨鯒鲬鯔鲻鯕鲯鯖鲭鯗鲞鯛鲷鯝鲴鯡鲱鯢鲵鯤鲲鯧鲳鯨鲸鯪鲮鯫鲰鯰鲶鯴鲺鯷鳀鯻𬶟"
      + "鯽鲫鯿鳊鰁鳈鰂鲗鰃鳂鰆䲠鰈鲽鰉鳇鰊𬶠鰌䲡鰍鳅鰏鲾鰐鳄鰒鳆鰓鳃鰛鳁鰜鳒鰟鳑鰠鳋鰣鲥"
      + "鰤𫚕鰥鳏鰧䲢鰨鳎鰩鳐鰭鳍鰮鳁鰱鲢鰲鳌鰳鳓鰵鳘鰶𬶭鰷鲦鰹鲣鰺鲹鰻鳗鰼鳛鰾鳔鱀𬶨鱂鳉"
      + "鱅鳙鱇𩾌鱈鳕鱉鳖鱒鳟鱔鳝鱖鳜鱗鳞鱘鲟鱚𬶮鱝鲼鱟鲎鱠鲙鱣鳣鱤鳡鱧鳢鱨鲿鱭鲚鱯鳠鱲𫚭"
      + "鱷鳄鱸鲈鱺鲡鳥鸟鳧凫鳩鸠鳬凫鳲鸤鳳凤鳴鸣鳶鸢鳾䴓鴆鸩鴇鸨鴉鸦鴒鸰鴕鸵鴛鸳鴝鸲鴞鸮"
      + "鴟鸱鴣鸪鴦鸯鴨鸭鴯鸸鴰鸹鴴鸻鴷䴕鴻鸿鴿鸽鵁䴔鵂鸺鵃鸼鵏𬷕鵐鹀鵑鹃鵒鹆鵓鹁鵜鹈鵝鹅"
      + "鵟𫛭鵠鹄鵡鹉鵪鹌鵬鹏鵮鹐鵯鹎鵰雕鵲鹊鵷鹓鵾鹍鶄䴖鶇鸫鶉鹑鶊鹒鶓鹋鶖鹙鶘鹕鶚鹗鶠𬸘"
      + "鶡鹖鶥鹛鶩鹜鶪䴗鶬鸧鶯莺鶱𬸣鶲鹟鶴鹤鶹鹠鶺鹡鶻鹘鶼鹣鶿鹚鷀鹚鷁鹢鷂鹞鷄鸡鷉䴘鷊鹝"
      + "鷓鹧鷖鹥鷗鸥鷙鸷鷚鹨鷟𬸦鷥鸶鷦鹪鷫鹔鷭𬸪鷯鹩鷲鹫鷳鹇鷴鹇鷸鹬鷹鹰鷺鹭鷽鸴鸂㶉鸇鹯"
      + "鸊䴙鸌鹱鸏鹲鸑𬸚鸕鸬鸘鹴鸚鹦鸛鹳鸝鹂鸞鸾鹵卤鹹咸鹺鹾鹼碱鹽盐麗丽麥麦麩麸麪面麫面"
      + "麬𤿲麯曲麳𪎌麴曲麵面麼么麽么黃黄黌黉點点黨党黲黪黴霉黶黡黷黩黽黾黿鼋鼂鼌鼉鼍鼕冬"
      + "鼴鼹齊齐齋斋齎赍齏齑齒齿齔龀齕龁齗龂齘𬹼齙龅齜龇齟龃齠龆齡龄齣出齦龈齧啮齪龊齬龉"
      + "齮𬺈齯𫠜齲龋齶腭齷龌齼𬺓龍龙龎厐龐庞龑䶮龔龚龕龛龜龟鿁䜤鿓鿒𠁞𠀾𠗣㓆𡃕𠴛𡅏𠲥𡑍𫭼"
      + "𡑭𡋗𡓾𡋀𡔖𡍣𡞵㛟𡠹㛿𡢃㛠𡮉𡭜𡮣𡭬𡳳𡳃𡻕岁𡾱㟜𢣚𢘝𢶫𢫞𢹿𢬦𣈶暅𣙎㭣𣞻𣘓𣠩𣞎𣠲𣑶𣯶毶"
      + "𣾷㳢𤁣𣺽𤅶𣷷𤓩𤊰𤪺㻘𤫩㻏𤳸𤳄𥊝𥅿𥌃𥅘𥕥𥐰𥖅𥐯𥗽𬒗𥢢䅪𥸠𥮋𥼽𥹥𦘧𡳒𦣎𦟗𦪙䑽𧜗䘞𧜵䙊"
      + "𧝞䘛𧟀𧝧𧩙䜥𧵳䞌𧶧䞎𨊰䢀𨊸䢁𨋢䢂𨤻𨤰𨦫䦀𨧀𬭊𨧜䦁𨨏𬭛𨭆𬭶𨭎𬭳𨯅䥿𩞯䭪𩠴𩠠𩣑䯃𩶘䲞"
      + "𰻞𰻝"
    static let map: [Character: Character] = {
        var m: [Character: Character] = [:]
        let c = Array(pairs)
        var i = 0
        while i + 1 < c.count { m[c[i]] = c[i+1]; i += 2 }
        return m
    }()
    static func convert(_ s: String) -> String { String(s.map { map[$0] ?? $0 }) }
}

final class AutoSync: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = AutoSync()

    @Published var musicStatus = "等待播放"
    @Published var weatherStatus = "等待定位"
    @Published var sourceNote = ""
    @Published var tpmsAlert = false        // 圆屏胎压危险报警回执

    private let ble = BleLink.shared
    private let loc = CLLocationManager()
    private let player = MPMusicPlayerController.systemMusicPlayer
    private var musicTimer: Timer?
    private var weatherTimer: Timer?
    private var lyricTimer: Timer?
    private var lyricLines: [(Double, String)] = []
    private var lyricKey = ""            // 歌词归属的曲目 key，切歌时立即失效
    private var lyricReady = false       // 当前曲目歌词是否已成功拉取
    private var lastKey = ""
    // 封面缓存 + 重连补推：圆屏每次开机封面缓冲会重置成默认海报，
    // 必须在 BLE 重连后无条件重推当前曲目封面，否则「后开机圆屏」永远不显示专辑。
    private var coverCache: [String: UIImage] = [:]   // title|artist → 已拉取封面（内存缓存）
    private var coverPushedKey = ""                   // 已成功推给圆屏封面的曲目 key
    private var lastBleConnected = false              // 检测圆屏重连沿
    private var lastCoord: CLLocationCoordinate2D?
    // 定位失败时的兜底坐标（北京），保证"立即刷新天气"一定能推数据给圆屏
    private let fallbackCoord = CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)

    // AMS（圆屏读 iPhone 正在播放，网易云等第三方播放器零操作）
    private var ams = AMSMetadata()
    private var amsKey = ""              // title|artist，用于检测切歌
    private var amsAt: Date = Date()     // 收到 PlaybackInfo 的时刻，用于推算进度
    private var amsRate: Double = 1
    private var amsElapsed: Double = 0
    // 系统音量滑块：必须持有持久的 MPVolumeView 实例并从其 subviews 取 UISlider。
    // 之前每次都新建 MPVolumeView() 再取 subviews，实例未加入视图层级时拿不到滑块，
    // 导致圆屏 +/- 音量键"按了没反应"。
    private let volumeView = MPVolumeView(frame: .zero)
    private var volumeSlider: UISlider?
    // 手机系统音量（音量键 / 控制中心 / 耳机）变化 → 实时同步给圆屏显示
    private var volumeObservation: NSKeyValueObservation?
    private var volumePollTimer: Timer?      // KVO 兜底：定时轮询系统音量
    private var lastReportedSystemVol: Int = -1

    func start() {
        MPMediaLibrary.requestAuthorization { _ in }
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        loc.requestWhenInUseAuthorization()
        loc.requestLocation()

        musicTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tickMusic() }
        weatherTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.fetchWeather() }
        // 圆屏上的媒体键 → 系统播放器
        MPRemoteCommandCenter.shared().nextTrackCommand.addTarget { _ in self.player.skipToNextItem(); return .success }
        MPRemoteCommandCenter.shared().previousTrackCommand.addTarget { _ in self.player.skipToPreviousItem(); return .success }
        ble.onNotify = { [weak self] s in self?.onDevice(s) }
        ble.onAmsFrame = { [weak self] d in self?.onAmsFrame(d) }
        // 监听手机系统音量变化：按手机音量键 / 耳机调节时，实时回传圆屏同步显示。
        // 之前只有「圆屏→手机」方向，手机→圆屏这一路完全没有，所以手机调音量圆屏不动。
        observeSystemVolume()
        // AMS 歌词按 250ms 推进（与圆屏 A6 进度独立，仅在歌词行变化时推送）
        lyricTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.pushAmsLyrics() }
        setupVolumeSlider()
        tickMusic()
    }

    /// 把持久 MPVolumeView 挂到当前 keyWindow（放到可视区外），拿到系统音量滑块。
    /// MPVolumeView 只有在视图层级里才会创建内部 UISlider。
    private func setupVolumeSlider() {
        func attach() {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let win = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.flatMap { $0.windows }.first
            guard let w = win else { return }
            self.volumeView.frame = CGRect(x: -1000, y: -1000, width: 1, height: 1)
            self.volumeView.isHidden = true
            if self.volumeView.superview == nil { w.addSubview(self.volumeView) }
            self.volumeSlider = self.volumeView.subviews.first { $0 is UISlider } as? UISlider
        }
        if Thread.isMainThread { attach() }
        else { DispatchQueue.main.async(execute: attach) }
    }

    /// 圆屏歌词用逗号分隔字段（#LY1,<内容>），内容里的半角逗号会把它截断，
    /// 中文歌词几乎都含逗号 → 大量歌词显示不全/空白。发送前替换成全角逗号（字库支持，视觉一致）。
    private func safeLyric(_ s: String) -> String {
        T2S.convert(s).replacingOccurrences(of: ",", with: "，")
         .replacingOccurrences(of: "\n", with: " ")
         .replacingOccurrences(of: "\r", with: " ")
         .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - AMS 零操作音乐同步（圆屏读 iPhone 正在播放 → 本 App 补封面/歌词）
    private func onAmsFrame(_ d: Data) {
        // 记录接收前的会话号：generation 变化=圆屏重启后新会话，需要强制重推封面。
        // 直接清 amsKey（而不是用局部变量），因为变更 generation 的那一帧本身常常还没 READY，
        // 会被下面的 guard 挡掉；粘住这个状态，等 READY 帧到达时 key != amsKey 必然成立。
        let genBefore = ams.generation
        _ = ams.receive(d)
        if genBefore != nil && ams.generation != genBefore {
            amsKey = ""
            coverPushedKey = ""
        }
        guard ams.ready else {
            if !ams.summary.isEmpty { musicStatus = ams.summary }
            return
        }
        // 播放状态与进度：解析 PlaybackInfo
        let parts = ams.values[4].text.split(separator: ",", omittingEmptySubsequences: false)
        if parts.count == 3, let rate = Double(parts[1]), let e = Double(parts[2]) {
            amsRate = rate; amsElapsed = e; amsAt = Date()
        }
        let playing = ams.playing ?? false
        let title = ams.title
        let artist = ams.artist

        if !title.isEmpty {
            let key = title + "|" + artist
            // 只有歌名/歌手真正变了才是切歌。原来写的 `|| changed` 是错的：
            // changed 表示"任一 AMS 字段更新"（进度每秒、封面等都会触发），
            // 导致每秒都当成切歌 → pushTrack 清空歌词并重拉 → 歌词永远定格在第一行。
            // 上面 generation 变化时已把 amsKey 清空，这里 key != amsKey 自然成立 →
            // 即使同一首歌也会重新 pushTrack 补封面，圆屏默认海报被覆盖。
            if key != amsKey {
                amsKey = key
                musicStatus = "零操作同步：\(title) · \(artist)"
                sourceNote = "来自 iPhone 正在播放（\(ams.player.isEmpty ? "系统媒体" : ams.player)）· 圆屏 AMS 直读"
                lastKey = key  // 抑制 Apple Music 回退重复推送
                pushTrack(title: title, artist: artist, artwork: nil)
            }
            // 进度/状态同步给圆屏音乐页（歌词时钟也用这份）
            let pos = Int(currentAmsPosition())
            let dur = Int(ams.duration ?? 0)
            ble.send("#Z,1,\(playing ? 1 : 0),7")
            ble.send("#MP,\(pos),\(dur)")
        }
    }

    /// 圆屏重连：重置 AMS 会话门槛，并立即补推封面（内存缓存优先，不依赖网络时序）
    private func onScreenReconnected() {
        ams = AMSMetadata()
        amsKey = ""
        coverPushedKey = ""
        ble.send("#AMS?")            // 让固件重发完整 AMS 快照
        // 立刻补封面：用 lastKey 拆出歌名/歌手，命中缓存即刻整张推送
        let parts = lastKey.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let t = String(parts[0]); let a = String(parts[1])
            if !t.isEmpty {
                ble.send("#MT,\(t)")
                ble.send("#MA,\(a)")
                pushCoverCached(title: t, artist: a)
            }
        }
    }

    /// 手动重新拉取歌曲信息（对应圆屏页按钮）：无视 amsKey 门槛，强制重推当前曲目+封面
    func repullCurrentTrack() {
        ble.send("#AMS?")
        if ams.ready && !ams.title.isEmpty {
            pushTrack(title: ams.title, artist: ams.artist, artwork: nil)
        } else if let item = player.nowPlayingItem, let t = item.title {
            pushTrack(title: t, artist: item.artist ?? "--",
                      artwork: item.artwork?.image(at: CGSize(width: 200, height: 200)))
        } else {
            // AMS 未就绪：至少把上一首的缓存封面再推一次
            let parts = lastKey.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                pushCoverCached(title: String(parts[0]), artist: String(parts[1]))
            }
        }
        musicStatus = "已重新拉取歌曲信息"
    }

    /// 封面推送：命中内存缓存直接整张下发，未命中才走 iTunes 异步拉取并缓存
    private func pushCoverCached(title: String, artist: String) {
        let key = title + "|" + artist
        if let img = coverCache[key] {
            ble.sendCover(img)
            coverPushedKey = key
            sourceNote = "封面已从本机缓存补推（不依赖网络）"
        } else {
            fetchCover(title: title, artist: artist)
        }
    }

    /// 由 AMS PlaybackInfo（elapsed + rate + 接收时刻）推算当前秒数
    private func currentAmsPosition() -> TimeInterval {
        let dt = Date().timeIntervalSince(amsAt)
        return max(0, amsElapsed + dt * amsRate)
    }

    private func pushAmsLyrics() {
        guard !ams.title.isEmpty else { return }
        // 只推送属于当前曲目且已成功拉取的歌词；切歌后旧歌词不再推送
        guard lyricReady, lyricKey == (ams.title + "|" + ams.artist), !lyricLines.isEmpty else { return }
        let t = currentAmsPosition()
        var idx = 0
        for (i, l) in lyricLines.enumerated() where l.0 <= t { idx = i }
        let a = safeLyric(lyricLines[idx].1)
        let b = idx + 1 < lyricLines.count ? safeLyric(lyricLines[idx + 1].1) : ""
        ble.send("#LY1,\(a)")
        ble.send("#LY2,\(b)")
    }

    // MARK: - 音乐自动同步
    private func tickMusic() {
        // 【关键修复】圆屏重连沿（冷开机 / 换屏 / 掉线重连）：
        // 圆屏每次开机封面缓冲都会重置成默认海报，且 AMS generation 从 1 重新计数。
        // App 若常驻，旧的 amsKey 门槛会让同一首歌不再触发 pushTrack → 专辑永不显示。
        // 这里无条件重置 AMS 会话、请求快照，并把缓存封面直接重推，覆盖所有启动顺序。
        if ble.connected != lastBleConnected {
            lastBleConnected = ble.connected
            if ble.connected { onScreenReconnected() }
        }
        // AMS 模式下（圆屏直读 iPhone），不走 Apple Music 回退，避免覆盖网易云曲目
        if ams.ready && !ams.title.isEmpty { return }
        if let item = player.nowPlayingItem, let t = item.title {
            let a = item.artist ?? "--"
            let key = t + "|" + a
            if key != lastKey {
                lastKey = key
                pushTrack(title: t, artist: a, artwork: item.artwork?.image(at: CGSize(width: 200, height: 200)))
                musicStatus = "自动同步：\(t) · \(a)"
                sourceNote = "系统正在播放（Apple Music / 本地音乐）"
            }
            let pos = Int(max(0, player.currentPlaybackTime))
            let dur = Int(max(1, item.playbackDuration))
            ble.send("#MP,\(pos),\(dur)")
            ble.send("#Z,1,\(player.playbackState == .playing ? 1 : 0),7")
            pushLyrics(at: player.currentPlaybackTime)
        } else if lastKey.isEmpty {
            musicStatus = "未获取到系统正在播放的曲目"
            sourceNote = "iOS 不允许第三方 App 读取网易云等 App 的 Now Playing 元数据；用快捷指令分享到 MotoPeek 即可自动补全歌名/封面/歌词"
        }
    }

    /// 网易云等第三方播放器：iOS 快捷指令「分享 → 打开 URL」motopeek://track?title=..&artist=..
    func applySharedTrack(title: String, artist: String) {
        guard !title.isEmpty else { return }
        lastKey = title + "|" + artist
        musicStatus = "自动同步：\(title) · \(artist)"
        sourceNote = "来自分享 / 快捷指令"
        pushTrack(title: title, artist: artist, artwork: nil)
    }

    private func pushTrack(title: String, artist: String, artwork: UIImage?) {
        ble.send("#MT,\(title)")
        ble.send("#MA,\(artist)")
        // 切歌：旧歌词立即作废并清空圆屏显示，避免"歌名变了歌词不变"
        // lyricKey 先置为当前歌曲 key，歌词尚未就绪时与 lyricLines 空值配合不推送
        lyricKey = title + "|" + artist
        lyricLines = []
        lyricReady = false
        ble.send("#LY1,")
        ble.send("#LY2,")
        if let img = artwork {
            coverCache[title + "|" + artist] = img
            ble.sendCover(img)
        } else {
            pushCoverCached(title: title, artist: artist)
        }
        fetchLyrics(title: title, artist: artist)
    }

    private func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    }

    private func fetchCover(title: String, artist: String) {
        let key = title + "|" + artist
        let q = enc("\(title) \(artist)")
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(q)&entity=song&limit=1") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] d, _, _ in
            guard let d = d,
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let r = (j["results"] as? [[String: Any]])?.first,
                  let s = r["artworkUrl100"] as? String,
                  let u = URL(string: s.replacingOccurrences(of: "100x100", with: "400x400")),
                  let imgData = try? Data(contentsOf: u), let img = UIImage(data: imgData) else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                // 拉取成功即入缓存：后续重连/重新拉取无需再等网络，秒级整张补推
                self.coverCache[key] = img
                // 只推仍属于当前曲目的封面，避免慢响应把新切歌的封面覆盖回旧图
                guard key == self.amsKey || key == self.lastKey else { return }
                self.ble.sendCover(img)
                self.coverPushedKey = key
            }
        }.resume()
    }

    private func fetchLyrics(title: String, artist: String) {
        let key = title + "|" + artist
        let url = URL(string: "https://lrclib.net/api/search?track_name=\(enc(title))&artist_name=\(enc(artist))")
        guard let url else { return }
        URLSession.shared.dataTask(with: url) { [weak self] d, _, _ in
            guard let self = self else { return }
            guard let d = d,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
            // lrclib 常返回多条（翻唱/不同版本）。优先取带时间轴 syncedLyrics 的那条，
            // 其次纯文本 plainLyrics；之前只取 arr.first 经常命中一个没歌词的条目 → "好多歌显示不了歌词"。
            var picked: [String: Any]?
            for cand in arr {
                if let sy = cand["syncedLyrics"] as? String, !sy.isEmpty { picked = cand; break }
            }
            if picked == nil { picked = arr.first { ($0["plainLyrics"] as? String ?? "").isEmpty == false } }
            guard let item = picked,
                  let lrc = (item["syncedLyrics"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
                            ?? (item["plainLyrics"] as? String) else { return }
            var lines: [(Double, String)] = []
            for raw in lrc.split(separator: "\n") {
                let s = String(raw)
                if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
                    let stamp = String(s[s.index(after: s.startIndex)..<close])
                    // 兼容 [mm:ss.xx] 与 [mm:ss] 两种时间戳
                    let parts = stamp.split(separator: ":")
                    if parts.count == 2, let m = Double(parts[0]), let sec = Double(parts[1]) {
                        lines.append((m * 60 + sec, String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)))
                    }
                } else if !s.hasPrefix("[") && !s.isEmpty {
                    // 跳过 [ar:..]/[ti:..] 等元数据行；纯文本歌词按 4 秒一行推进
                    lines.append((Double(lines.count) * 4, s))
                }
            }
            // 按时间排序，去掉空行与重复的翻译行占位
            let cleaned = lines.filter { !$0.1.isEmpty }.sorted { $0.0 < $1.0 }
            DispatchQueue.main.async {
                // 只有仍属于当前曲目时才落地，防止慢响应把旧歌词覆盖回来
                guard self.lyricKey == key else { return }
                self.lyricLines = cleaned
                self.lyricReady = !cleaned.isEmpty
                if cleaned.isEmpty { self.musicStatus = "未找到歌词：\(self.ams.title)" }
            }
        }.resume()
    }

    private func pushLyrics(at t: TimeInterval) {
        guard !lyricLines.isEmpty else { return }
        var idx = 0
        for (i, l) in lyricLines.enumerated() where l.0 <= t { idx = i }
        let a = safeLyric(lyricLines[idx].1)
        let b = idx + 1 < lyricLines.count ? safeLyric(lyricLines[idx + 1].1) : ""
        ble.send("#LY1,\(a)")
        ble.send("#LY2,\(b)")
    }

    // 圆屏媒体键（T,M,P / T,M,N / T,M,T / T,M,V,n）
    private func onDevice(_ s: String) {
        // 【关键修复】不要因为 AMS 有歌名就跳过圆屏的切歌/暂停命令。
        // 固件 hidMediaKey() 是三选一：HID 就绪→发 HID；否则 AMS control；两者都不可用才回退发 T,M,x。
        // 所以 App 收到 T,M,x 本身就说明固件那条路没走通，App 必须兜底执行——否则
        // "固件以为 App 执行、App 以为固件执行"互相甩锅，切歌键一个都按不动。
        // 原先 `let amsDrives = ams.ready && !ams.title.isEmpty` + `if !amsDrives` 正是这个死锁。
        // 重复控制风险不存在：固件 HID 成功时根本不发 T,M,x（只走一条通道）。
        switch s {
        case "T,TPMS,ALERT":
            // 固件确认胎压危险：记录状态，供胎压页显示醒目提示（圆屏已本地鸣叫跳页）
            tpmsAlert = true
        case "TPR,OK":
            // 固件已恢复实况（退出模拟报警）：清掉 App 上的报警提示
            tpmsAlert = false
        case "T,M,P": player.skipToPreviousItem()
        case "T,M,N": player.skipToNextItem()
        case "T,M,T":
            if player.playbackState == .playing { player.pause() } else { player.play() }
        default:
            if s.hasPrefix("T,M,V,"), let v = Int(s.dropFirst(6)) {
                setSystemVolume(v)
            }
        }
    }

    /// 手机系统音量变化 → 圆屏同步。用 KVO 监听 outputVolume，覆盖物理音量键、
    /// 控制中心、耳机线控等所有系统级调节（这些都不经过本 App，之前圆屏收不到）。
    /// 圆屏固件在「本地按键抑制期」内会忽略回显，故回环不会把圆屏自己的 +/- 覆盖掉。
    private func observeSystemVolume() {
        let session = AVAudioSession.sharedInstance()
        // 不再 setCategory(.playback)+setActive：那会抢占音频会话、打断正在播放的网易云/QQ音乐，
        // 而圆屏 AMS 直读正依赖这些第三方播放器继续播放。outputVolume 的 KVO 与轮询都不需要激活本 App 会话。
        // 保险一：KVO 即时通知（前台、会话活跃时最灵敏）
        volumeObservation = session.observe(\.outputVolume, options: [.initial, .new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            let pct = Int((v * 100).rounded())
            DispatchQueue.main.async { self?.reportSystemVolumeToDevice(pct) }
        }
        // 保险二：0.5s 轮询兜底。iOS 上 KVO 在后台/会话未激活时常不触发，
        // 轮询直接读 outputVolume，覆盖所有情况（物理键/控制中心/耳机）。reportSystemVolumeToDevice 内已去重，
        // 两条路径不会重复推送；同一路也不额外增加蓝牙流量（值没变就被 guard 拦掉）。
        volumePollTimer?.invalidate()
        volumePollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            let pct = Int((AVAudioSession.sharedInstance().outputVolume * 100).rounded())
            self?.reportSystemVolumeToDevice(pct)
        }
    }

    private func reportSystemVolumeToDevice(_ pct: Int) {
        let v = max(0, min(100, pct))
        // 去重：音量未真正变化时不刷屏，也避免与 setSystemVolume 的延迟回显互相打架
        guard v != lastReportedSystemVol else { return }
        lastReportedSystemVol = v
        ble.send("#VOL,\(v)")
    }

    /// 圆屏 +/- 调系统媒体音量。圆屏发来的是「目标绝对音量 0~100」。
    /// 关键修复：不要立即把回读的旧 outputVolume 用 #VOL 发回圆屏——系统音量写入是异步的，
    /// 立即回读拿到旧值会覆盖圆屏刚加的 5，导致"只能+5-5就按不动"。延迟回读并做目标保护。
    private var lastVolTarget: Int = -1
    private func setSystemVolume(_ targetValue: Int) {
        func apply() {
            let target = max(0, min(100, targetValue))
            lastVolTarget = target
            let v = Float(target) / 100

            // 写入系统音量：持久 slider 优先，KVC 兜底（耳机同样走系统媒体音量）
            if volumeSlider == nil { setupVolumeSlider() }
            var wrote = false
            if let sl = volumeSlider {
                sl.setValue(v, animated: false)
                sl.sendActions(for: .valueChanged)
                wrote = true
            } else if let sl = MPVolumeView(frame: .zero).value(forKey: "systemVolumeSlider") as? UISlider {
                sl.setValue(v, animated: false)
                sl.sendActions(for: .valueChanged)
                wrote = true
            }
            if !wrote { setupVolumeSlider() }

            // 延迟 0.5s 等系统音量真正写入后再回读。回读若仍明显落后目标，说明写入被系统节流，
            // 此时以目标值发回圆屏（保证连续点击每一次都生效），否则用真实回读值。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                let actual = Int((AVAudioSession.sharedInstance().outputVolume * 100).rounded())
                let stale = self.lastVolTarget < 0 || abs(actual - self.lastVolTarget) > 8
                let instant = self.lastVolTarget < 0 ? actual : self.lastVolTarget
                self.ble.send("#VOL,\(stale ? instant : actual)")
            }
        }
        if Thread.isMainThread { apply() }
        else { DispatchQueue.main.async(execute: apply) }
    }

    // MARK: - 天气自动同步（定位 + 和风天气 QWeather，需配置 Key）
    func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        lastCoord = locations.last?.coordinate
        fetchWeather()
    }
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        weatherStatus = "定位失败：\(error.localizedDescription)"
    }

    private func wmoIcon(_ c: Int) -> Int {
        switch c {
        case 0: return 0              // 晴
        case 1, 2: return 1           // 多云
        case 3: return 2              // 阴
        case 45, 48: return 7         // 雾
        case 51...57, 80, 81: return 3 // 小雨
        case 61...67, 82: return 4    // 中雨
        case 95...99: return 5        // 雷雨
        case 71...77, 85, 86: return 6 // 雪
        default: return 1
        }
    }
    private func wmoDesc(_ c: Int) -> String {
        switch wmoIcon(c) {
        case 0: return "晴"; case 1: return "多云"; case 2: return "阴"
        case 3: return "小雨"; case 4: return "中雨"; case 5: return "雷雨"
        case 6: return "雪"; default: return "雾"
        }
    }

    func fetchWeather() {
        // 圆屏天气页已换成 MotoNav 同款黑底矢量风格，数据源改为和风天气 QWeather。
        // 没配 Key 时 QWeather 会推一条提示到圆屏；有 Key 时按定位取实况+逐小时推送。
        var c: CLLocationCoordinate2D
        if let known = lastCoord {
            c = known
        } else {
            loc.requestLocation()
            c = fallbackCoord
        }
        QWeather.shared.request(coord: c)
        weatherStatus = QWeather.shared.displaySummary
        // QWeather 异步完成后同步状态到 UI
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.weatherStatus = QWeather.shared.displaySummary
        }
    }
}
